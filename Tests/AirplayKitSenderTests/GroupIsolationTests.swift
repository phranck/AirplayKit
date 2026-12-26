//
//  GroupIsolationTests.swift
//  One receiver in trouble, and what the others notice of it.
//
//  Copyright © 2026 LAYERED. All rights reserved.
//

import Foundation
import XCTest
@testable import AirplayKitSender

final class GroupIsolationTests: XCTestCase {
    private var receivers: [SimulatedReceiver] = []
    private var timingPeer: SimulatedTimingPeer!
    private var group: AirPlayGroupSender?

    /// Short waits, for tests that are not about the waiting.
    private static let brisk = AirPlayGroupSender.Patience(minimum: 0.1, silent: 0.2, clock: 0.3,
                                                           anchor: 1, retry: 0.05)

    /// A value that several threads touch.
    private final class Shared<Value> {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value { change { $0 } }
        @discardableResult
        func change<Result>(_ body: (inout Value) -> Result) -> Result {
            lock.lock()
            defer { lock.unlock() }
            return body(&stored)
        }
    }

    /**
     Notes when the machine left this process standing.

     It has nothing to do with the group, so a group that holds itself up does not
     hold it up. Only what stops every thread stops this one too.
     */
    private final class Heartbeat {
        private let stalls = Shared<[ClosedRange<TimeInterval>]>([])
        private let beating = Shared(true)

        init() {
            Thread.detachNewThread { [stalls, beating] in
                var last = ProcessInfo.processInfo.systemUptime
                while beating.value {
                    Thread.sleep(forTimeInterval: ALACFrame.packetDuration)
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - last > 0.05 { stalls.change { $0.append(last...now) } }
                    last = now
                }
            }
        }

        func stop() { beating.change { $0 = false } }

        /// How much of a stretch of time the machine was standing.
        func stalled(between start: TimeInterval, and end: TimeInterval) -> TimeInterval {
            stalls.value.reduce(0) { $0 + max(0, min($1.upperBound, end) - max($1.lowerBound, start)) }
        }
    }

    private var heartbeat: Heartbeat!

    override func setUpWithError() throws {
        timingPeer = try SimulatedTimingPeer()
        heartbeat = Heartbeat()
    }

    override func tearDown() {
        // First the receivers, so that one that answers nothing holds nobody up.
        receivers.forEach { $0.hangUp() }
        group?.close()
        timingPeer.close()
        heartbeat.stop()
        group = nil
        receivers = []
    }

    private func receiver(_ id: String,
                          answer: @escaping (String) -> Int = { _ in 200 }) throws -> SimulatedReceiver {
        let made = try SimulatedReceiver(id, answer: answer)
        receivers.append(made)
        return made
    }

    private func open(_ members: [SimulatedReceiver], patience: AirPlayGroupSender.Patience = brisk,
                      heldLimit: Int = GroupMember.mostHeldPackets) throws -> AirPlayGroupSender {
        let opened = try AirPlayGroupSender(receivers: members.map(\.endpoint), senderName: "Test",
                                            ports: timingPeer.ports, patience: patience,
                                            heldLimit: heldLimit)
        group = opened
        return opened
    }

    private func losses(of group: AirPlayGroupSender) -> Shared<[String]> {
        let lost = Shared<[String]>([])
        group.observeMemberLoss { id, _ in lost.change { $0.append(id) } }
        return lost
    }

    @discardableResult
    private func wait(_ limit: TimeInterval = 5, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while !condition() {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return true
    }

    private func seconds(_ body: () throws -> Void) rethrows -> TimeInterval {
        let began = ProcessInfo.processInfo.systemUptime
        try body()
        return ProcessInfo.processInfo.systemUptime - began
    }

    /// Every block is there, opens, follows the one before it and came on time.
    private func assertUndisturbed(_ receiver: SimulatedReceiver, file: StaticString = #filePath,
                                   line: UInt = #line) {
        // Still arriving, rather than having been fine until it stopped.
        let before = receiver.blocks.count
        XCTAssertTrue(wait(1) { receiver.blocks.count > before + 20 }, "nothing arrives any more",
                      file: file, line: line)
        let blocks = receiver.blocks
        XCTAssertTrue(blocks.allSatisfy(\.opened), "a block did not open", file: file, line: line)
        for (index, pair) in zip(blocks, blocks.dropFirst()).enumerated() {
            let (one, next) = pair
            guard next.sequence == one.sequence + 1, next.nonce == one.nonce + 1,
                  next.timestamp == one.timestamp &+ UInt32(ALACFrame.framesPerPacket) else {
                return XCTFail("the sequence breaks after block \(index)", file: file, line: line)
            }
        }
        // The macOS runner now and then stops the whole process, which is not the group's pause.
        let gap = zip(blocks, blocks.dropFirst()).map {
            $1.at - $0.at - heartbeat.stalled(between: $0.at, and: $1.at)
        }.max() ?? 0
        XCTAssertLessThan(gap, 0.5, "the audio paused", file: file, line: line)
    }

    // MARK: - One of several fails

    func testAReceiverThatStopsReadingIsLostWithoutDisturbingTheOther() throws {
        let good = try receiver("good"), stuck = try receiver("stuck")
        let group = try open([good, stuck], heldLimit: 60)
        let lost = losses(of: group)

        stuck.stopReadingAudio()

        XCTAssertTrue(wait(20) { group.memberIDs == ["good"] })
        assertUndisturbed(good)
        XCTAssertTrue(wait { lost.value == ["stuck"] })
        XCTAssertTrue(group.isRunning)
    }

    func testAReceiverThatHangsUpIsLostOnceAndTheOtherIsToldItsPeers() throws {
        let good = try receiver("good"), gone = try receiver("gone")
        let group = try open([good, gone])
        let lost = losses(of: group)
        XCTAssertEqual((good.requests("SETPEERS").last?.body as? [String])?.count, 2)

        gone.hangUp()

        XCTAssertTrue(wait { (good.requests("SETPEERS").last?.body as? [String])?.count == 1 })
        assertUndisturbed(good)
        XCTAssertEqual(lost.value, ["gone"])
        XCTAssertEqual(group.memberIDs, ["good"])
        XCTAssertTrue(group.isRunning)
    }

    func testLosingTheLastReceiverEndsTheGroupWithAReason() throws {
        let first = try receiver("first"), second = try receiver("second")
        let group = try open([first, second])
        let stops = Shared<[String?]>([])
        group.stoppedHandler = { reason in stops.change { $0.append(reason) } }

        first.hangUp()
        XCTAssertTrue(wait { group.memberIDs == ["second"] })
        XCTAssertTrue(group.isRunning)
        second.hangUp()

        XCTAssertTrue(wait { !group.isRunning && !stops.value.isEmpty })
        XCTAssertEqual(stops.value.count, 1)
        XCTAssertTrue(group.endedBecause?.contains("second") == true, group.endedBecause ?? "no reason")
        XCTAssertEqual(stops.value.first, group.endedBecause)
    }

    func testARefusedFreshAnchorLosesOnlyThatReceiver() throws {
        let refuses = Shared(false)
        let good = try receiver("good")
        let bad = try receiver("bad") { $0 == "ANCHOR" && refuses.value ? 400 : 200 }
        let group = try open([good, bad])
        let lost = losses(of: group)

        refuses.change { $0 = true }
        try group.reanchor()

        XCTAssertTrue(wait { lost.value == ["bad"] })
        assertUndisturbed(good)
        XCTAssertEqual(good.requests("ANCHOR").count, 2)
        XCTAssertTrue(group.isRunning)
    }

    func testAReceiverThatRefusesItsPeersDoesNotStopAnotherFromJoining() throws {
        let refuses = Shared(false)
        let good = try receiver("good"), new = try receiver("new")
        let bad = try receiver("bad") { $0 == "SETPEERS" && refuses.value ? 500 : 200 }
        let group = try open([good, bad])
        let lost = losses(of: group)

        refuses.change { $0 = true }
        try group.add(new.endpoint)

        XCTAssertEqual(group.memberIDs, ["good", "new"])
        XCTAssertTrue(wait { lost.value == ["bad"] })
        assertUndisturbed(good)
        assertUndisturbed(new)
    }

    // MARK: - Leaving

    func testRemovingAReceiverDuringABlockedWriteReturnsPromptly() throws {
        let good = try receiver("good"), stuck = try receiver("stuck")
        let group = try open([good, stuck])
        stuck.stopReadingAudio()
        stuck.stopAnswering()
        Thread.sleep(forTimeInterval: 5)

        XCTAssertLessThan(try seconds { try group.remove("stuck") }, GroupMember.goodbyeLimit + 1)
        XCTAssertEqual(group.memberIDs, ["good"])
        assertUndisturbed(good)
    }

    func testClosingDuringABlockedWriteReturnsPromptly() throws {
        let stuck = try receiver("stuck")
        let group = try open([stuck])
        stuck.stopReadingAudio()
        Thread.sleep(forTimeInterval: 5)

        XCTAssertLessThan(seconds { group.close() }, 1)
        XCTAssertFalse(group.isRunning)
    }

    // MARK: - Joining

    func testAFreshTimelineDuringAJoinReachesTheNewReceiver() throws {
        let sender = Shared<AirPlayGroupSender?>(nil)
        let asked = Shared(0)
        let first = try receiver("first")
        let new = try receiver("new") { name in
            guard name == "ANCHOR", asked.change({ $0 += 1; return $0 }) == 1 else { return 200 }
            // The group moves on whilst this receiver is still thinking.
            try? sender.value?.reanchor()
            Thread.sleep(forTimeInterval: 1)
            return 200
        }
        let group = try open([first])
        sender.change { $0 = group }
        defer { sender.change { $0 = nil } }

        try group.add(new.endpoint)

        assertUndisturbed(first)
        assertUndisturbed(new)
        let old = try XCTUnwrap(first.requests("ANCHOR").last), joined = try XCTUnwrap(new.requests("ANCHOR").last)
        XCTAssertEqual(first.requests("ANCHOR").count, 2)
        XCTAssertEqual(try XCTUnwrap(joined.origin), try XCTUnwrap(old.origin), accuracy: 0.0001)
        XCTAssertEqual(new.blocks.first?.timestamp, joined.rtpTime)
    }

    func testAJoinWaitsForAReceiverThatTakesTheClockOnLate() throws {
        let patience = AirPlayGroupSender.Patience(minimum: 0.1, silent: 0.2, clock: 10,
                                                   anchor: 0, retry: 0.05)
        let peer = timingPeer!
        let told = Shared<TimeInterval?>(nil)
        let new = try receiver("new") { name in
            if name == "SETPEERS" {
                peer.contest(for: 3.5)
                told.change { $0 = ProcessInfo.processInfo.systemUptime }
            }
            // Refused outright until it follows, and nothing is retried here.
            if name == "ANCHOR", let told = told.value,
               ProcessInfo.processInfo.systemUptime - told < 3.5 { return 400 }
            return 200
        }
        let group = try open([try receiver("first")], patience: patience)

        try group.add(new.endpoint)

        XCTAssertEqual(new.requests("ANCHOR").map(\.status), [200])
        let asked = try XCTUnwrap(new.requests("SETPEERS").first), anchor = try XCTUnwrap(new.requests("ANCHOR").first)
        XCTAssertGreaterThan(anchor.at - asked.at, 3.5)
        XCTAssertLessThan(anchor.at - asked.at, 7)
    }

    func testAReceiverThatNeverTakesTheClockOnIsStartedAtTheLimit() throws {
        let patience = AirPlayGroupSender.Patience(minimum: 0.1, silent: 0.2, clock: 2,
                                                   anchor: 0, retry: 0.05)
        let peer = timingPeer!
        let new = try receiver("new") { name in
            if name == "SETPEERS" { peer.contest(for: 60) }
            return 200
        }
        let group = try open([try receiver("first")], patience: patience)

        try group.add(new.endpoint)

        let told = try XCTUnwrap(new.requests("SETPEERS").first), anchor = try XCTUnwrap(new.requests("ANCHOR").first)
        XCTAssertEqual(anchor.at - told.at, 2, accuracy: 0.7)
        XCTAssertEqual(group.memberIDs, ["first", "new"])
    }

    /// A receiver that needs to see this much of the sender's Sync before it accepts an anchor.
    private func lateReceiver(_ id: String, needing duration: TimeInterval) throws -> SimulatedReceiver {
        let peer = timingPeer!
        let told = Shared<TimeInterval>(.infinity)
        return try receiver(id) { name in
            if name == "SETPEERS" { told.change { $0 = min($0, ProcessInfo.processInfo.systemUptime) } }
            return name == "ANCHOR" && Double(peer.syncs(since: told.value)) * 0.125 < duration ? 400 : 200
        }
    }

    func testARefusedAnchorIsAskedForAgainWhenJoining() throws {
        let patience = AirPlayGroupSender.Patience(minimum: 0.1, silent: 3, clock: 3,
                                                   anchor: 10, retry: 0.25)
        let first = try receiver("first"), late = try lateReceiver("late", needing: 4)
        let group = try open([first], patience: patience)

        try group.add(late.endpoint)

        let anchors = late.requests("ANCHOR")
        XCTAssertGreaterThan(anchors.count, 1)
        XCTAssertEqual(anchors.last?.status, 200)
        XCTAssertEqual(Set(anchors.map(\.rtpTime)).count, anchors.count, "an anchor was sent twice")
        assertUndisturbed(late)
        assertUndisturbed(first)
        XCTAssertEqual(late.blocks.first?.timestamp, anchors.last?.rtpTime)
        XCTAssertEqual(try XCTUnwrap(anchors.last?.origin),
                       try XCTUnwrap(first.requests("ANCHOR").last?.origin), accuracy: 0.0001)
    }

    func testARefusedAnchorIsAskedForAgainWhenOpening() throws {
        let patience = AirPlayGroupSender.Patience(minimum: 0.1, silent: 0.2, clock: 0.2,
                                                   anchor: 10, retry: 0.25)
        let first = try receiver("first"), late = try lateReceiver("late", needing: 5.5)

        _ = try open([first, late], patience: patience)

        assertUndisturbed(first)
        assertUndisturbed(late)
        let last = try XCTUnwrap(late.requests("ANCHOR").last), same = try XCTUnwrap(first.requests("ANCHOR").last)
        XCTAssertEqual(last.origin, same.origin)
        XCTAssertEqual(first.blocks.first?.timestamp, last.rtpTime)
    }

    func testAnAnchorRefusedForGoodFailsTheJoinAndNamesTheRequest() throws {
        let first = try receiver("first")
        let never = try receiver("never") { $0 == "ANCHOR" ? 400 : 200 }
        let group = try open([first])

        XCTAssertThrowsError(try group.add(never.endpoint)) { error in
            guard case .senderFailed = SenderFailureKind(error) else {
                return XCTFail("a refused anchor is not a refusal to pair: \(error)")
            }
        }

        XCTAssertGreaterThan(never.requests("ANCHOR").count, 2)
        XCTAssertEqual(never.requests("TEARDOWN").count, 2)
        let reason = group.endedBecause ?? ""
        XCTAssertTrue(reason.contains("SETRATEANCHORTIME") && reason.contains("400"), reason)
        XCTAssertEqual(group.memberIDs, ["first"])
        assertUndisturbed(first)
    }

    func testOtherRefusalsAreNotAskedAgain() throws {
        let first = try receiver("first")
        let locked = try receiver("locked") { $0 == "PAIR" ? 403 : 200 }
        let broken = try receiver("broken") { $0 == "ANCHOR" ? 500 : 200 }
        let group = try open([first])

        XCTAssertThrowsError(try group.add(locked.endpoint)) { error in
            guard case .pairingRefused = SenderFailureKind(error) else {
                return XCTFail("a refusal to pair has to say so: \(error)")
            }
        }
        XCTAssertEqual(locked.requests("PAIR").count, 1)
        XCTAssertTrue(group.endedBecause?.contains("403") == true)

        XCTAssertThrowsError(try group.add(broken.endpoint))
        XCTAssertEqual(broken.requests("ANCHOR").count, 1)
        XCTAssertEqual(group.memberIDs, ["first"])
    }
}
