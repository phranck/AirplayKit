//
//  AirPlayGroupSender.swift
//  One audio timeline and one PTP clock for multiple receivers.
//
//  Copyright © 2026 LAYERED. All rights reserved.
//

import Foundation

package enum GroupFailure: Error, Equatable {
    case needsReceiver
    case duplicateReceiver
    case receiverNotInGroup
    case volumeUnavailable
    case groupEnded
    case memberFellBehind
}

package final class AirPlayGroupSender {
    package struct Endpoint {
        package let id: String
        package let host: String
        package let port: UInt16

        package init(id: String, host: String, port: UInt16) {
            self.id = id
            self.host = host
            self.port = port
        }
    }

    /**
     How long a receiver is given to take on the sender's clock.

     All counted from the moment it was told its peers.
     */
    struct Patience {
        /// The shortest wait measured to work, for a joining Sonos (F-127 and F-129).
        var minimum: TimeInterval = 3
        /// For a receiver that sends no PTP at all, which some never do (F-085).
        var silent: TimeInterval = 5
        /// For one that sends PTP without following. It is tried anyway after this.
        var clock: TimeInterval = 10
        /// How long a refused anchor is asked for again.
        var anchor: TimeInterval = 15
        /// The pause between two such attempts.
        var retry: TimeInterval = 0.5
    }

    /**
     The least time between now and the moment the next frame is heard.

     A frame sent later than this may come too late to be heard, so the group
     takes a fresh timeline. Another sender saw a Sonos lose the start or play
     late where an anchor was less than this ahead (F-154).
     */
    static let leastLead: TimeInterval = 0.75

    /// As many packets as fit into the longest lead a timeline has.
    private static let mostSent = Int((AirPlaySender.anchorLead / ALACFrame.packetDuration).rounded(.up))

    private static let silence = [Int16](repeating: 0, count: ALACFrame.framesPerPacket * ALACFrame.channelCount)

    private let patience: Patience
    private let heldLimit: Int
    private let timing: Session.Timing
    private let clock: PTPGrandmaster
    private let ring = SampleRing(capacity: AirPlaySender.ringFrames * ALACFrame.channelCount)
    private let senderName: String
    private let volumeMemory: ReceiverVolumeMemory?

    /// Guards the fields below. Never held across a request to a receiver.
    private let state = NSLock()

    /// Held for a whole membership change, so two never talk to the receivers at
    /// once. The pump never takes it. Taken before `state` where both are needed.
    private let changes = NSLock()
    private var members: [GroupMember] = []

    /// Whether ``add(_:)`` is running, during which an emptied group is not over yet.
    private var joining = false

    /// The receiver whose anchor is being placed. It is already given audio, to hold.
    private var joiner: GroupMember?
    private var timeline: GroupTimeline?

    /// Moves with every fresh timeline, so a join can tell that its anchor went stale.
    private var timelineRevision = 0
    private var nextFrame: UInt64 = 0

    /// The programme's packets that went out on this timeline and may not have been
    /// heard yet, oldest first. They are kept whilst muted as well.
    private var sent: [[Int16]] = []
    private var muted = false
    private var running = true
    private var priming = true
    private var pump: Thread?
    private var volumePoller: Thread?
    private var eventHandler: ((String, EventChannel.Request) -> Void)?
    private var volumeHandler: ((String, Float) -> Void)?
    private var memberLossHandler: ((String, String) -> Void)?
    private var handlerForStop: ((String?) -> Void)?
    private var lastFailure: String?

    package convenience init(receivers: [Endpoint], senderName: String,
                             volumeMemory: ReceiverVolumeMemory? = nil) throws {
        try self.init(receivers: receivers, senderName: senderName, volumeMemory: volumeMemory,
                      ports: .airPlay)
    }

    init(receivers: [Endpoint], senderName: String, volumeMemory: ReceiverVolumeMemory? = nil,
         ports: PTPGrandmaster.Ports, patience: Patience = Patience(),
         heldLimit: Int = GroupMember.mostHeldPackets) throws {
        guard !receivers.isEmpty else { throw GroupFailure.needsReceiver }
        guard Set(receivers.map(\.id)).count == receivers.count else {
            throw GroupFailure.duplicateReceiver
        }
        timing = Session.Timing.newGroup()
        clock = try PTPGrandmaster(clockID: UInt64(bitPattern: timing.clockIdentifier), ports: ports)
        self.patience = patience
        self.heldLimit = heldLimit
        self.senderName = senderName
        self.volumeMemory = volumeMemory

        do {
            for endpoint in receivers {
                let member = try GroupMember(id: endpoint.id, host: endpoint.host,
                                             port: endpoint.port, senderName: senderName,
                                             timing: timing, heldLimit: heldLimit)
                members.append(member)
                try volumeMemory?.restoreVolume(for: endpoint.id) { try member.setVolume($0) }
                if let level = member.currentVolume { volumeMemory?.remember(level, for: endpoint.id) }
                try clock.register(member.connection.peerAddress)
            }
            // Both receivers first contest their own clocks. The sender's
            // Announce and Sync traffic must reach them before the first anchor.
            let asked = ProcessInfo.processInfo.systemUptime
            for member in members { try setPeers(of: member, among: members) }
            for member in members { waitForClock(of: member, since: asked) }
            timeline = try startTogether(since: asked)
            let opened = members
            for member in opened { watchEvents(of: member) }
            startPump()
            startVolumePoller()
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    package var isRunning: Bool {
        state.lock()
        defer { state.unlock() }
        return running
    }

    package var memberIDs: [String] {
        state.lock()
        defer { state.unlock() }
        return members.map(\.id)
    }

    package var heldFrames: Int { ring.held / ALACFrame.channelCount }

    /**
     How many seconds from now a frame written now is heard.

     What is in the ring goes out before that frame, so its place on the
     timeline follows from it, and the clock says how far away that place is.

     @returns The seconds, or nil whilst silence goes out until enough audio is
     buffered, whilst a fresh timeline is due, and once the group is over.
     */
    package var latency: TimeInterval? {
        state.lock()
        defer { state.unlock() }
        guard running, !priming, let lead, lead >= Self.leastLead else { return nil }
        return lead + Double(heldFrames) / Double(ALACFrame.sampleRate)
    }

    /// How many seconds from now the next frame is heard. Called with `state` held.
    private var lead: TimeInterval? {
        guard let timeline, let reading = clock.reading() else { return nil }
        let now = GroupTimeline(reading: reading, ahead: 0, sampleRate: ALACFrame.sampleRate)
        return timeline.seconds(ofFrame: nextFrame) - now.baseSeconds
    }

    /**
     Throws away what has not gone out, and buffers anew before audio goes out again.

     What follows usually takes a moment to come. Silence goes out at full speed
     until then, so the timeline keeps its lead and the new audio has no holes.
     Whilst muted, what went out has not been heard, so it is thrown away as well.
     */
    package func discardHeldAudio() -> Int {
        state.lock()
        defer { state.unlock() }
        priming = true
        // As silence rather than nothing, so what follows keeps its moment.
        if muted { sent = sent.map { _ in Self.silence } }
        return ring.drain() / ALACFrame.channelCount
    }

    package var isMuted: Bool {
        state.lock()
        defer { state.unlock() }
        return muted
    }

    /**
     Silences every receiver, or lets the programme be heard again, without waiting for any.

     The receivers drop what they hold and are sent the same stretch once more, as
     silence or as audio. The programme goes on either way, and the volume of a
     receiver has no part in it, so none can be left silent.
     */
    package func setMuted(_ muted: Bool) throws {
        state.lock()
        defer { state.unlock() }
        guard running else { throw GroupFailure.groupEnded }
        guard muted != self.muted else { return }
        self.muted = muted
        resendWhatIsAhead()
    }

    /**
     Replaces what the receivers have not played yet. Called with `state` held.

     The packets keep the moments they are heard at and get new places in the
     stream. A receiver may drop everything before the place a flush names, so
     using the old places again would lose the packets that are sent now.

     They start as far behind the last packet on the timeline as they are ahead of
     now. So the anchor alone puts everything sent before into the past, for a
     receiver that refuses the flush.
     */
    private func resendWhatIsAhead() {
        // With less left than that, the pump is about to take a fresh timeline.
        guard let timeline, let lead, lead >= Self.leastLead else { return }
        let again = sent.suffix(Int((lead - Self.leastLead) / ALACFrame.packetDuration))
        let ahead = lead - Double(again.count) * ALACFrame.packetDuration
        let skipped = Int((ahead / ALACFrame.packetDuration).rounded(.up))
        let mapping = GroupTimeline(baseSeconds: timeline.baseSeconds
                                    - Double(again.count + skipped) * ALACFrame.packetDuration,
                                    sampleRate: ALACFrame.sampleRate)
        let firstFrame = nextFrame &+ UInt64(skipped * ALACFrame.framesPerPacket)
        guard let anchor = mapping.anchor(forFrame: firstFrame) else { return }
        self.timeline = mapping
        let packets = again.map { muted ? Self.silence : $0 }
        for member in members {
            member.restart(at: anchor, clockIdentifier: timing.clockIdentifier, with: packets)
        }
        // It gets this anchor after the one it is being asked to accept, so it need not start over.
        joiner?.restart(at: anchor, clockIdentifier: timing.clockIdentifier, with: packets)
        nextFrame = firstFrame &+ UInt64(packets.count * ALACFrame.framesPerPacket)
    }

    package var groupID: String { timing.groupUUID }

    package var endedBecause: String? {
        state.lock()
        defer { state.unlock() }
        return lastFailure
    }

    package var stoppedHandler: ((String?) -> Void)? {
        get {
            state.lock()
            defer { state.unlock() }
            return handlerForStop
        }
        set {
            state.lock()
            handlerForStop = newValue
            state.unlock()
        }
    }

    package func write(_ samples: UnsafeBufferPointer<Int16>) -> WriteOutcome {
        guard isRunning else { return .ended }
        return ring.write(samples) ? .taken : .bufferFull
    }

    package func add(_ endpoint: Endpoint) throws {
        changes.lock()
        defer { changes.unlock() }
        guard isRunning else { throw GroupFailure.groupEnded }
        guard !memberIDs.contains(endpoint.id) else { throw GroupFailure.duplicateReceiver }

        state.lock()
        joining = true
        state.unlock()
        do {
            try join(endpoint)
        } catch {
            // The error names the request that was refused and its status.
            state.lock()
            joining = false
            let abandoned = members.isEmpty
            if !abandoned { lastFailure = "adding \(endpoint.id): \(error)" }
            state.unlock()
            // The last member was lost meanwhile, and this one was to replace it.
            if abandoned { close() }
            throw error
        }
    }

    private func join(_ endpoint: Endpoint) throws {
        let member = try GroupMember(id: endpoint.id, host: endpoint.host,
                                     port: endpoint.port, senderName: senderName,
                                     timing: timing, heldLimit: heldLimit)
        var committed = false
        defer { if !committed { member.close(); clock.unregister(member.connection.peerAddress) } }
        try volumeMemory?.restoreVolume(for: endpoint.id) { try member.setVolume($0) }
        if let level = member.currentVolume { volumeMemory?.remember(level, for: endpoint.id) }
        try clock.register(member.connection.peerAddress)

        do {
            let asked = ProcessInfo.processInfo.systemUptime
            publishPeers(with: member)
            try setPeers(of: member, among: currentMembers + [member])
            waitForClock(of: member, since: asked)
            try startJoining(member, since: asked)
            committed = true
        } catch {
            publishPeers()
            throw error
        }
        watchEvents(of: member)
    }

    package func remove(_ id: String) throws {
        changes.lock()
        defer { changes.unlock() }
        state.lock()
        guard running else { state.unlock(); throw GroupFailure.groupEnded }
        guard let index = members.firstIndex(where: { $0.id == id }) else {
            state.unlock()
            throw GroupFailure.receiverNotInGroup
        }
        let departing = members.remove(at: index)
        let isLast = members.isEmpty
        state.unlock()
        departing.events.stoppedHandler = nil
        departing.close()
        clock.unregister(departing.connection.peerAddress)
        if isLast { close() } else { publishPeers() }
    }

    package func volume(of id: String) throws -> Float? {
        state.lock()
        let member = members.first { $0.id == id }
        state.unlock()
        guard let member else { throw GroupFailure.receiverNotInGroup }
        return member.currentVolume
    }

    package func setVolume(_ level: Float, of id: String) throws {
        guard isRunning else { throw GroupFailure.groupEnded }
        state.lock()
        let member = members.first { $0.id == id }
        state.unlock()
        guard let member else { throw GroupFailure.receiverNotInGroup }
        let clamped = min(max(level, 0), 1)
        try member.setVolume(clamped)
        sendVolumeChange(id: id, level: clamped)
    }

    package func setVolume(_ level: Float) throws {
        guard isRunning else { throw GroupFailure.groupEnded }
        state.lock()
        let current = members
        state.unlock()
        let clamped = min(max(level, 0), 1)
        for member in current {
            try member.setVolume(clamped)
            sendVolumeChange(id: member.id, level: clamped)
        }
    }

    package var averageVolume: Float? {
        state.lock()
        let current = members
        state.unlock()
        let levels = current.compactMap(\.currentVolume)
        guard !current.isEmpty, levels.count == current.count else { return nil }
        return levels.reduce(0, +) / Float(levels.count)
    }

    package func setAverageVolume(_ level: Float) throws {
        guard level.isFinite else { throw GroupFailure.volumeUnavailable }
        guard isRunning else { throw GroupFailure.groupEnded }
        state.lock()
        let current = members
        state.unlock()
        let levels = current.compactMap(\.currentVolume)
        guard levels.count == current.count,
              let planned = GroupVolumePlan.levels(for: levels, average: level) else {
            throw GroupFailure.volumeUnavailable
        }
        for (member, adjusted) in zip(current, planned) {
            try member.setVolume(adjusted)
            sendVolumeChange(id: member.id, level: adjusted)
        }
    }

    package func observeVolume(_ handler: ((String, Float) -> Void)?) {
        state.lock()
        volumeHandler = handler
        state.unlock()
    }

    package func observeMemberLoss(_ handler: ((String, String) -> Void)?) {
        state.lock()
        memberLossHandler = handler
        state.unlock()
    }

    package func observeEvents(_ handler: ((String, EventChannel.Request) -> Void)?) {
        state.lock()
        eventHandler = handler
        let current = members
        state.unlock()
        for member in current {
            let id = member.id
            member.events.requestHandler = handler.map { callback in
                { request in callback(id, request) }
            }
        }
    }

    package func close() {
        state.lock()
        guard running else { state.unlock(); return }
        running = false
        let current = members
        members = []
        let worker = pump
        let poller = volumePoller
        let stopped = handlerForStop
        let failure = lastFailure
        state.unlock()

        for member in current { member.audio.stop() }
        if let worker, Thread.current !== worker {
            let deadline = Date().addingTimeInterval(AirPlaySender.pumpExitTimeout)
            while !worker.isFinished, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        if let poller, Thread.current !== poller {
            let deadline = Date().addingTimeInterval(AirPlaySender.pumpExitTimeout)
            while !poller.isFinished, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        for member in current { member.close() }
        clock.close()
        ring.drain()
        stopped?(failure)
    }

    private var currentMembers: [GroupMember] {
        state.lock()
        defer { state.unlock() }
        return members
    }

    private func setPeers(of member: GroupMember, among group: [GroupMember]) throws {
        let others = group.filter { $0 !== member }.map { $0.connection.peerAddress }
        try member.session.setPeers([member.connection.localAddress] + others)
    }

    /// Tells every member who is in the group now, and gives up only those that cannot be told.
    /// Called with `changes` held.
    private func publishPeers(with newcomer: GroupMember? = nil) {
        let current = currentMembers
        let group = current + (newcomer.map { [$0] } ?? [])
        for member in current {
            do { try setPeers(of: member, among: group) }
            catch { lose(member, because: "updating peers: \(error)") }
        }
    }

    private func recordFailure(_ detail: String) {
        state.lock()
        lastFailure = detail
        state.unlock()
    }

    // MARK: - Starting on the shared clock

    /// Waits until a receiver shows that it follows this clock, or until its time is up.
    /// It is started either way, since not every receiver shows it.
    private func waitForClock(of member: GroupMember, since asked: TimeInterval) {
        while isRunning {
            let standing = clock.standing(of: member.connection.peerAddress)
            let limit: TimeInterval
            switch standing {
            case .following: limit = patience.minimum
            case .silent: limit = patience.silent
            case .undecided: limit = patience.clock
            }
            if ProcessInfo.processInfo.systemUptime - asked >= limit { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    /// Whether a refused anchor is worth another attempt. A receiver answers 400
    /// to a timeline it does not know (F-103), which passes once it follows it.
    private func mayAskAgain(after error: Error, since asked: TimeInterval) -> Bool {
        guard case RTSPFailure.receiverAnswered(status: 400, _, _) = error else { return false }
        return ProcessInfo.processInfo.systemUptime - asked < patience.anchor
    }

    /// Starts the first members on one timeline, which is taken afresh for every attempt.
    private func startTogether(since asked: TimeInterval) throws -> GroupTimeline {
        while true {
            guard let reading = clock.reading() else { throw SenderFailure.receiverAnnouncedNoClock }
            let mapping = GroupTimeline(reading: reading, ahead: AirPlaySender.anchorLead,
                                        sampleRate: ALACFrame.sampleRate)
            guard let anchor = mapping.anchor(forFrame: 0) else {
                throw SenderFailure.receiverAnnouncedNoClock
            }
            do {
                for member in members {
                    member.prepare(at: anchor.rtpTime)
                    try member.place(anchor, clockIdentifier: timing.clockIdentifier)
                }
                for member in members { member.release() }
                return mapping
            } catch {
                guard mayAskAgain(after: error, since: asked) else { throw error }
                Thread.sleep(forTimeInterval: patience.retry)
            }
        }
    }

    /**
     Brings one receiver onto the running timeline.

     It is given audio from the very frame its anchor names, and holds it until
     the receiver has accepted that anchor. So nothing waits for the round trip,
     and its first block is the one the anchor speaks of.
     */
    private func startJoining(_ member: GroupMember, since asked: TimeInterval) throws {
        while true {
            state.lock()
            guard running, let anchor = timeline?.anchor(forFrame: nextFrame) else {
                state.unlock()
                throw GroupFailure.groupEnded
            }
            let revision = timelineRevision
            member.prepare(at: anchor.rtpTime)
            joiner = member
            state.unlock()

            var refusal: Error?
            do { try member.place(anchor, clockIdentifier: timing.clockIdentifier) }
            catch { refusal = error }

            state.lock()
            joiner = nil
            if refusal == nil, running, revision == timelineRevision, member.isIntact {
                members.append(member)
                joining = false
                let handler = eventHandler
                let id = member.id
                member.events.requestHandler = handler.map { callback in
                    { request in callback(id, request) }
                }
                member.release()
                state.unlock()
                return
            }
            state.unlock()

            if let refusal {
                guard mayAskAgain(after: refusal, since: asked) else { throw refusal }
                Thread.sleep(forTimeInterval: patience.retry)
            }
        }
    }

    // MARK: - Losing a member

    private func watchEvents(of member: GroupMember) {
        member.events.stoppedHandler = { [weak self, weak member] reason in
            guard let self, let member else { return }
            self.lose(member, because: reason)
        }
        // It may have stopped before anybody was listening.
        if !member.events.running { lose(member, because: "the event connection closed") }
    }

    /**
     Gives up one member and keeps the rest playing.

     Every way a receiver fails on its own ends here, once. It is out of the
     group when this returns. Saying goodbye to it takes requests, so that is
     left to a thread of its own, and so is ending a group that has nobody left.
     */
    private func lose(_ member: GroupMember, because reason: String) {
        state.lock()
        guard running, let index = members.firstIndex(where: { $0 === member }) else {
            state.unlock()
            return
        }
        members.remove(at: index)
        // Now rather than after the goodbye, so a receiver that is added again
        // at once is not taken off the clock by the end of its last session.
        clock.unregister(member.connection.peerAddress)
        let isLast = members.isEmpty && !joining
        if members.isEmpty { lastFailure = "\(member.id): \(reason)" }
        let handler = isLast ? nil : memberLossHandler
        state.unlock()

        let worker = Thread { [self] in
            if isLast { close() }
            member.events.stoppedHandler = nil
            // Before anybody hears of it, so that a receiver added again at once
            // is not still holding this session.
            member.close()
            handler?(member.id, reason)
            changes.lock()
            defer { changes.unlock() }
            publishPeers()
        }
        worker.name = "AirplayKit.groupMemberLoss"
        worker.start()
    }

    private func startPump() {
        let worker = Thread { [weak self] in self?.pumpLoop() }
        worker.name = "AirplayKit.groupAudio"
        pump = worker
        worker.start()
    }

    private func startVolumePoller() {
        let worker = Thread { [weak self] in self?.volumeLoop() }
        worker.name = "AirplayKit.groupVolume"
        volumePoller = worker
        worker.start()
    }

    private func volumeLoop() {
        while isRunning {
            state.lock()
            let current = members
            state.unlock()
            for member in current where !member.isClosed {
                if let level = try? member.refreshVolume() {
                    sendVolumeChange(id: member.id, level: level)
                }
                if let level = member.currentVolume { volumeMemory?.remember(level, for: member.id) }
            }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    private func sendVolumeChange(id: String, level: Float) {
        volumeMemory?.remember(level, for: id)
        state.lock()
        let handler = volumeHandler
        state.unlock()
        handler?(id, level)
    }

    /**
     Reads the next packet, or fills it with silence where no audio comes in time.

     Called with `state` held, which it lets go only whilst it sleeps. So what it
     read is handed over before anybody else sees that it left the ring.
     */
    private func fill(_ packet: inout [Int16]) {
        if priming, heldFrames >= AirPlaySender.primeFrames { priming = false }
        let until = ProcessInfo.processInfo.systemUptime + ALACFrame.packetDuration * 4
        while !priming, running {
            if ring.read(into: &packet) { return }
            guard ProcessInfo.processInfo.systemUptime < until else { break }
            state.unlock()
            Thread.sleep(forTimeInterval: 0.001)
            state.lock()
        }
        for index in packet.indices { packet[index] = 0 }
    }

    private func pumpLoop() {
        var packet = Self.silence
        var due = ProcessInfo.processInfo.systemUptime

        while isRunning {
            var lost: [(member: GroupMember, error: Error)] = []
            state.lock()
            fill(&packet)
            // Before the packet, so that none goes out too late to be heard. A slow
            // receiver starts no second one, because the lead is counted from now
            // and not from its answer.
            if let lead, lead < Self.leastLead {
                do { try takeFreshTimeline() }
                catch {
                    state.unlock()
                    recordFailure("group reanchor: \(error)")
                    close()
                    return
                }
                due = ProcessInfo.processInfo.systemUptime
            }
            // Handed over under the lock, so that a receiver joining at this
            // moment gets either this packet or the next one as its first.
            let audible = muted ? Self.silence : packet
            for member in members {
                do { try member.write(audible) }
                catch { lost.append((member, error)) }
            }
            try? joiner?.write(audible)
            if sent.count == Self.mostSent { sent.removeFirst() }
            sent.append(packet)
            nextFrame &+= UInt64(ALACFrame.framesPerPacket)
            state.unlock()
            for (member, error) in lost { lose(member, because: "sending audio: \(error)") }

            due += ALACFrame.packetDuration
            let now = ProcessInfo.processInfo.systemUptime
            if due > now { Thread.sleep(forTimeInterval: due - now) }
        }
    }

    /// Puts the group on a fresh timeline from the next frame on. Each member's
    /// own writer sends the anchor, so none of them waits for another.
    func reanchor() throws {
        state.lock()
        defer { state.unlock() }
        try takeFreshTimeline()
    }

    /// Does what ``reanchor()`` says. Called with `state` held, and sends nothing itself.
    private func takeFreshTimeline() throws {
        guard let reading = clock.reading() else { throw SenderFailure.receiverAnnouncedNoClock }
        let now = GroupTimeline(reading: reading, ahead: AirPlaySender.anchorLead,
                                sampleRate: ALACFrame.sampleRate)
        let mapping = GroupTimeline(baseSeconds: now.baseSeconds
                                    - Double(nextFrame) / Double(ALACFrame.sampleRate),
                                    sampleRate: ALACFrame.sampleRate)
        guard let anchor = mapping.anchor(forFrame: nextFrame) else {
            throw SenderFailure.receiverAnnouncedNoClock
        }
        timeline = mapping
        timelineRevision += 1
        sent = []
        for member in members {
            member.reanchor(anchor, clockIdentifier: timing.clockIdentifier)
        }
    }
}
