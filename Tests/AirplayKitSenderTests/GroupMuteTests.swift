//
//  GroupMuteTests.swift
//  What the speakers of a group are heard playing when it is muted and unmuted.
//
//  Copyright © 2026 LAYERED. All rights reserved.
//

import Foundation
import XCTest
@testable import AirplayKitSender

#if canImport(Glibc)
import Glibc
#endif

/**
 Every packet of the programme carries its own number, so each one can be found
 again. What a receiver plays is worked out from what reached it: a block sounds
 at the moment its anchor names, unless it came too late or was flushed before.
 */
final class GroupMuteTests: XCTestCase {
    /// One packet of the programme, at the moment it is heard.
    private struct Sound {
        let number: Int
        let at: Double
    }

    /// The longest a mute may take to be heard, of the two seconds a receiver holds.
    private static let promptly = 0.15

    /// The lead a receiver is promised, and the time to tell it.
    private static let soundReturns = AirPlayGroupSender.leastLead + 0.15

    /// The longest a join may take to get past pairing, whose arithmetic alone can take the macOS
    /// runner more than eight seconds.
    private static let pairing: TimeInterval = 60

    /// What the packets of a second source count on from.
    private static let newSource = 10_000

    private static let brisk = AirPlayGroupSender.Patience(minimum: 0.1, silent: 0.2, clock: 0.3,
                                                           anchor: 1, retry: 0.05)

    private var receivers: [SimulatedReceiver] = []
    private var timingPeer: SimulatedTimingPeer!
    private var group: AirPlayGroupSender!
    private var programme: Programme?

    override func setUpWithError() throws { timingPeer = try SimulatedTimingPeer() }

    override func tearDown() {
        programme?.stop()
        receivers.forEach { $0.hangUp() }
        group?.close()
        timingPeer.close()
        programme = nil
        group = nil
        receivers = []
    }

    // MARK: - Playing and listening

    /// Keeps the group's buffer filled with numbered packets, on a thread of its own.
    private final class Programme {
        private let lock = NSLock()
        private var playing = true

        /// @param last The number before the first packet, so that two sources can be told apart.
        init(for group: AirPlayGroupSender, after last: Int = 0) {
            Thread.detachNewThread { [weak self] in
                var number = Int16(last)
                while self?.isPlaying == true {
                    guard group.heldFrames < AirPlaySender.primeFrames + 4 * ALACFrame.framesPerPacket else {
                        Thread.sleep(forTimeInterval: 0.002)
                        continue
                    }
                    var samples = [Int16](repeating: 0, count: ALACFrame.framesPerPacket * ALACFrame.channelCount)
                    samples[0] = number + 1
                    // A group that is over takes nothing more.
                    guard samples.withUnsafeBufferPointer({ group.write($0) }) == .taken else { return }
                    number += 1
                }
            }
        }

        private var isPlaying: Bool {
            lock.lock()
            defer { lock.unlock() }
            return playing
        }

        func stop() {
            lock.lock()
            playing = false
            lock.unlock()
        }
    }

    private func receiver(_ id: String,
                          answer: @escaping (String) -> Int = { _ in 200 }) throws -> SimulatedReceiver {
        let made = try SimulatedReceiver(id, answer: answer)
        receivers.append(made)
        return made
    }

    private func play(on members: [SimulatedReceiver]) throws {
        group = try AirPlayGroupSender(receivers: members.map(\.endpoint), senderName: "Test",
                                       ports: timingPeer.ports, patience: Self.brisk)
        programme = Programme(for: group)
        for member in members {
            XCTAssertTrue(wait { !self.sounds(of: member).isEmpty }, "nothing is heard")
        }
    }

    @discardableResult
    private func wait(_ limit: TimeInterval = 8, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while !condition() {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return true
    }

    private var uptime: Double { ProcessInfo.processInfo.systemUptime }

    /// How far the clock the group announces is ahead of the one the receivers note times with.
    private var clockOffset: Double {
        var instant = timespec()
        clock_gettime(CLOCK_MONOTONIC, &instant)
        return Double(instant.tv_sec) + Double(instant.tv_nsec) / 1_000_000_000 - uptime
    }

    /// Everything a receiver has been heard playing up to now, in the order it was heard.
    private func sounds(of receiver: SimulatedReceiver) -> [Sound] {
        let offset = clockOffset
        let now = uptime
        let requests = receiver.requests.filter {
            $0.status == 200 && ["ANCHOR", "PAUSE", "FLUSHBUFFERED"].contains($0.name)
        }
        let blocks = receiver.blocks.filter { !$0.marks.isEmpty }
        var heard: [Sound] = []
        var flushed: UInt32 = 0
        for (index, request) in requests.enumerated() {
            if request.name == "FLUSHBUFFERED" {
                flushed = (request.body as? [String: Any])?["flushUntilSeq"] as? UInt32 ?? 0
            }
            guard request.name == "ANCHOR", let origin = request.origin else { continue }
            let end = index + 1 < requests.count ? requests[index + 1].at : now
            for block in blocks where block.sequence >= flushed {
                let mark = block.marks[0]
                let at = origin - offset + Double(mark.frame) / Double(ALACFrame.sampleRate)
                if at >= request.at, at >= block.at, at < end {
                    heard.append(Sound(number: Int(mark.value), at: at))
                }
            }
        }
        return heard.sorted { $0.at < $1.at }
    }

    /// Checks that every packet sounds at the moment it would have without any muting.
    private func assertInPlace(_ sounds: [Sound], file: StaticString = #filePath, line: UInt = #line) {
        guard let first = sounds.first else { return XCTFail("nothing was heard", file: file, line: line) }
        for sound in sounds {
            let due = first.at + Double(sound.number - first.number) * ALACFrame.packetDuration
            guard abs(sound.at - due) < 0.001 else {
                return XCTFail("packet \(sound.number) is \(sound.at - due) seconds off", file: file, line: line)
            }
        }
    }

    // MARK: - Muting

    func testMutingIsHeardAtOnce() throws {
        let speaker = try receiver("speaker")
        try play(on: [speaker])

        let asked = uptime
        try group.setMuted(true)
        Thread.sleep(forTimeInterval: 1)

        let last = try XCTUnwrap(sounds(of: speaker).last)
        XCTAssertLessThan(last.at - asked, Self.promptly)
        XCTAssertTrue(group.isMuted)
    }

    func testUnmutingIsHeardAtOnceAndTheProgrammeWentOn() throws {
        let speaker = try receiver("speaker")
        try play(on: [speaker])
        let latency = try XCTUnwrap(group.latency)
        try group.setMuted(true)
        Thread.sleep(forTimeInterval: 0.7)

        let asked = uptime
        try group.setMuted(false)
        XCTAssertTrue(wait { (self.sounds(of: speaker).last?.at ?? 0) > asked + 2.5 })

        let all = sounds(of: speaker)
        let first = try XCTUnwrap(all.first { $0.at > asked })
        XCTAssertLessThan(first.at - asked, Self.soundReturns)
        assertInPlace(all)
        // Nothing is missing after it either, neither from what is sent again nor where the rest follows.
        let after = all.filter { $0.at > asked }.map(\.number)
        XCTAssertEqual(after, Array(first.number..<(first.number + after.count)))
        XCTAssertEqual(try XCTUnwrap(group.latency), latency, accuracy: 0.1)
        XCTAssertFalse(group.isMuted)
    }

    func testNoVolumeIsSet() throws {
        let speaker = try receiver("speaker")
        try play(on: [speaker])
        try group.setMuted(true)
        try group.setMuted(false)
        try group.setMuted(true)
        XCTAssertTrue(wait { speaker.requests("FLUSHBUFFERED").count > 0 })
        group.close()

        XCTAssertTrue(speaker.requests("SET_PARAMETER").isEmpty)
    }

    func testAReceiverThatJoinsAMutedGroupStartsSilentAndIsHeardWithTheOthers() throws {
        let first = try receiver("first"), second = try receiver("second")
        try play(on: [first])
        try group.setMuted(true)

        try group.add(second.endpoint)
        // Its first block is heard two seconds after it was sent.
        XCTAssertTrue(wait { second.blocks.count > 0 })
        Thread.sleep(forTimeInterval: AirPlaySender.anchorLead + 0.2)
        XCTAssertTrue(sounds(of: second).isEmpty)

        let asked = uptime
        try group.setMuted(false)
        XCTAssertTrue(wait { !self.sounds(of: second).isEmpty })
        Thread.sleep(forTimeInterval: 0.3)

        let here = sounds(of: first).filter { $0.at > asked }, there = sounds(of: second)
        XCTAssertLessThan(try XCTUnwrap(there.first).at - asked, Self.soundReturns)
        assertInPlace(sounds(of: first))
        assertInPlace(there)
        let shared = try XCTUnwrap(here.first { $0.number == there.last?.number } ?? here.last)
        let same = try XCTUnwrap(there.first { $0.number == shared.number })
        XCTAssertEqual(shared.at, same.at, accuracy: 0.001)
    }

    func testAMuteWhilstAReceiverIsJoiningSilencesItToo() throws {
        let first = try receiver("first")
        // It thinks about its anchor until the group is muted, so the mute always falls into the join.
        let thinking = DispatchSemaphore(value: 0), muted = DispatchSemaphore(value: 0)
        let slow = try receiver("slow") { request in
            if request == "ANCHOR" {
                thinking.signal()
                _ = muted.wait(timeout: .now() + 5)
                // Muting brings it another anchor, which it takes at once.
                muted.signal()
            }
            return 200
        }
        try play(on: [first])
        let joined = expectation(description: "joined")
        let group = self.group!
        Thread.detachNewThread {
            do { try group.add(slow.endpoint) } catch { XCTFail("not added: \(error)") }
            joined.fulfill()
        }
        XCTAssertEqual(thinking.wait(timeout: .now() + Self.pairing), .success, "never got as far as joining")
        // Audible packets pile up for it meanwhile, and those must not be heard.
        Thread.sleep(forTimeInterval: 0.3)
        try group.setMuted(true)
        muted.signal()
        wait(for: [joined], timeout: 8)
        Thread.sleep(forTimeInterval: AirPlaySender.anchorLead + 0.5)

        XCTAssertTrue(sounds(of: slow).isEmpty)
        XCTAssertGreaterThan(slow.blocks.count, 0)
    }

    /**
     When a slow receiver took the last change asked for.

     How long its answers take depends on the machine. How many it had to give does
     not: the one it was at and the last, and none for the changes in between.
     */
    private func lastChange(of receiver: SimulatedReceiver, after asked: Double, _ name: String) throws -> Double {
        let changes = receiver.requests(name).filter { $0.at > asked }
        XCTAssertLessThanOrEqual(changes.count, 2, "changes that no longer count were sent")
        return max(asked, changes.last?.at ?? asked)
    }

    func testQuickTogglingEndsAsAskedOnASlowReceiver() throws {
        let speaker = try receiver("speaker") { request in
            if request == "ANCHOR" || request == "FLUSHBUFFERED" { Thread.sleep(forTimeInterval: 0.03) }
            return 200
        }
        try play(on: [speaker])

        for index in 0..<21 {
            try group.setMuted(index % 2 == 0)
            Thread.sleep(forTimeInterval: 0.01)
        }
        let muted = uptime
        Thread.sleep(forTimeInterval: 1)
        let flush = try lastChange(of: speaker, after: muted, "FLUSHBUFFERED")
        XCTAssertLessThan(try XCTUnwrap(sounds(of: speaker).last).at - flush, Self.promptly)

        for index in 0..<21 {
            try group.setMuted(index % 2 == 1)
            Thread.sleep(forTimeInterval: 0.01)
        }
        let unmuted = uptime
        XCTAssertTrue(wait { (self.sounds(of: speaker).last?.at ?? 0) > unmuted + 0.5 })
        let anchor = try lastChange(of: speaker, after: unmuted, "ANCHOR")
        let due = max(anchor, unmuted + AirPlayGroupSender.leastLead)
        XCTAssertLessThan(try XCTUnwrap(sounds(of: speaker).first { $0.at > unmuted }).at - due, Self.promptly)
        assertInPlace(sounds(of: speaker))

        let blocks = speaker.blocks
        XCTAssertTrue(blocks.allSatisfy(\.opened))
        for (one, next) in zip(blocks, blocks.dropFirst()) {
            XCTAssertEqual(next.sequence, one.sequence + 1)
            XCTAssertEqual(next.nonce, one.nonce + 1)
        }
    }

    func testAReceiverThatDoesNotAnswerHoldsUpNeitherTheCallNorTheOther() throws {
        let good = try receiver("good"), stuck = try receiver("stuck")
        try play(on: [good, stuck])
        stuck.stopAnswering()

        let asked = uptime
        try group.setMuted(true)
        XCTAssertLessThan(uptime - asked, 0.05)
        Thread.sleep(forTimeInterval: 0.7)

        XCTAssertLessThan(try XCTUnwrap(sounds(of: good).last).at - asked, Self.promptly)
    }

    func testAReceiverThatRefusesTheFlushStaysAndPlaysNothingAtAWrongTime() throws {
        let speaker = try receiver("speaker") { $0 == "FLUSHBUFFERED" ? 455 : 200 }
        try play(on: [speaker])

        let asked = uptime
        try group.setMuted(true)
        Thread.sleep(forTimeInterval: 1)

        XCTAssertLessThan(try XCTUnwrap(sounds(of: speaker).last).at - asked, Self.promptly)
        assertInPlace(sounds(of: speaker))

        let again = uptime
        try group.setMuted(false)
        XCTAssertTrue(wait { (self.sounds(of: speaker).last?.at ?? 0) > again + 0.5 })
        assertInPlace(sounds(of: speaker))
        XCTAssertEqual(group.memberIDs, ["speaker"])
    }

    func testAudioDiscardedWhilstMutedIsNotHeardAfterwards() throws {
        let speaker = try receiver("speaker")
        try play(on: [speaker])
        try group.setMuted(true)
        let muted = uptime
        programme?.stop()
        Thread.sleep(forTimeInterval: 0.1)

        _ = group.discardHeldAudio()
        programme = Programme(for: group, after: Self.newSource)
        XCTAssertTrue(wait { self.group.latency != nil })
        let latency = try XCTUnwrap(group.latency)
        try group.setMuted(false)
        XCTAssertEqual(try XCTUnwrap(group.latency), latency, accuracy: 0.1)
        XCTAssertTrue(wait { (self.sounds(of: speaker).last?.number ?? 0) > Self.newSource + 20 })

        let after = sounds(of: speaker).filter { $0.at > muted + Self.promptly }
        XCTAssertEqual(after.filter { $0.number <= Self.newSource }.count, 0, "the old source is heard")
        XCTAssertEqual(after.first?.number, Self.newSource + 1)
        assertInPlace(after)
    }

    func testAReceiverJoinsWhilstTheGroupIsToggledAllTheTime() throws {
        let first = try receiver("first")
        let slow = try receiver("slow") { request in
            if request == "ANCHOR" { Thread.sleep(forTimeInterval: 0.2) }
            return 200
        }
        try play(on: [first])
        let joined = expectation(description: "joined")
        let group = self.group!
        Thread.detachNewThread {
            do { try group.add(slow.endpoint) } catch { XCTFail("not added: \(error)") }
            joined.fulfill()
        }
        XCTAssertTrue(wait(Self.pairing) { slow.requests("SETPEERS").count > 0 }, "never got as far as joining")
        for index in 0..<40 {
            try group.setMuted(index % 2 == 0)
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertEqual(group.memberIDs, ["first", "slow"], "kept out by the toggling")
        wait(for: [joined], timeout: 8)

        let asked = uptime
        XCTAssertTrue(wait { (self.sounds(of: slow).last?.at ?? 0) > asked + 0.5 })
        let here = sounds(of: first).filter { $0.at > asked }, there = sounds(of: slow).filter { $0.at > asked }
        assertInPlace(there)
        let shared = try XCTUnwrap(there.first)
        XCTAssertEqual(try XCTUnwrap(here.first { $0.number == shared.number }).at, shared.at, accuracy: 0.001)
    }

    func testAMutedGroupStaysSilentOnAFreshTimeline() throws {
        let speaker = try receiver("speaker")
        try play(on: [speaker])
        try group.setMuted(true)
        let muted = uptime
        Thread.sleep(forTimeInterval: 0.3)
        try group.reanchor()
        Thread.sleep(forTimeInterval: AirPlaySender.anchorLead + 0.5)
        XCTAssertLessThan(try XCTUnwrap(sounds(of: speaker).last).at - muted, Self.promptly)

        let asked = uptime
        try group.setMuted(false)
        XCTAssertTrue(wait { (self.sounds(of: speaker).last?.at ?? 0) > asked })
        XCTAssertLessThan(try XCTUnwrap(sounds(of: speaker).first { $0.at > asked }).at - asked, Self.soundReturns)
    }

    func testAGroupMutedBeforeAnythingIsPlayedStartsSilent() throws {
        let speaker = try receiver("speaker")
        group = try AirPlayGroupSender(receivers: [speaker.endpoint], senderName: "Test",
                                       ports: timingPeer.ports, patience: Self.brisk)
        try group.setMuted(true)
        programme = Programme(for: group)
        XCTAssertTrue(wait { self.group.latency != nil })
        Thread.sleep(forTimeInterval: AirPlaySender.anchorLead + 0.5)
        XCTAssertTrue(sounds(of: speaker).isEmpty)

        try group.setMuted(false)
        XCTAssertTrue(wait(1.5) { !self.sounds(of: speaker).isEmpty })
    }

    func testAGroupThatIsOverCannotBeMuted() throws {
        try play(on: [try receiver("speaker")])
        group.close()
        XCTAssertThrowsError(try group.setMuted(true)) { XCTAssertEqual($0 as? GroupFailure, .groupEnded) }
    }
}
