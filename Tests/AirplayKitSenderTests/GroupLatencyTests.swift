//
//  GroupLatencyTests.swift
//  When the speakers of a group play what is written to it now.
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
 Every write ends in one numbered sample and the rest of it is silence. A
 receiver finds that sample again, and its place on the timeline together with
 the anchor says when it is heard. That is what the group's answer is held against.
 */
final class GroupLatencyTests: XCTestCase {
    /// What the group said right after one write, and between which two readings of its clock.
    private struct Answer {
        let number: Int16
        let latency: TimeInterval
        let asked: ClosedRange<Double>
    }

    /// How far writing may fall behind before a run says nothing: half of what is buffered first.
    private static let mostBehind = Double(AirPlaySender.primeFrames) / Double(ALACFrame.sampleRate) / 2

    private var receiver: SimulatedReceiver!
    private var timingPeer: SimulatedTimingPeer!
    private var group: AirPlayGroupSender!
    private var lastNumber: Int16 = 0

    override func setUpWithError() throws { try openGroup() }

    override func tearDown() { closeGroup() }

    /// @param answerTime How long the receiver takes to accept an anchor.
    private func openGroup(anchorTakes answerTime: TimeInterval = 0) throws {
        timingPeer = try SimulatedTimingPeer()
        receiver = try SimulatedReceiver("speaker") { request in
            if request == "ANCHOR" { Thread.sleep(forTimeInterval: answerTime) }
            return 200
        }
        let brisk = AirPlayGroupSender.Patience(minimum: 0.1, silent: 0.2, clock: 0.3, anchor: 1, retry: 0.05)
        group = try AirPlayGroupSender(receivers: [receiver.endpoint], senderName: "Test",
                                       ports: timingPeer.ports, patience: brisk)
    }

    private func closeGroup() {
        receiver.hangUp()
        group.close()
        timingPeer.close()
    }

    /// The clock the group announces to its receivers.
    private var clockNow: Double {
        var instant = timespec()
        clock_gettime(CLOCK_MONOTONIC, &instant)
        return Double(instant.tv_sec) + Double(instant.tv_nsec) / 1_000_000_000
    }

    @discardableResult
    private func wait(_ limit: TimeInterval = 5, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while !condition() {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.002)
        }
        return true
    }

    @discardableResult
    private func write(frames: Int) -> Int16 {
        lastNumber += 1
        var samples = [Int16](repeating: 0, count: frames * ALACFrame.channelCount)
        samples[samples.count - ALACFrame.channelCount] = lastNumber
        XCTAssertEqual(samples.withUnsafeBufferPointer { group.write($0) }, .taken)
        return lastNumber
    }

    /// Writes and asks at once when the next frame would be heard.
    private func ask(afterWriting frames: Int, line: UInt = #line) throws -> Answer {
        let number = write(frames: frames)
        let before = clockNow
        let latency = try XCTUnwrap(group.latency, "no answer", line: line)
        return Answer(number: number, latency: latency, asked: before...clockNow)
    }

    /// Checks an answer against where the receiver found the sample, on the anchor in force there.
    private func assertHeard(_ answer: Answer, line: UInt = #line) throws {
        // Fills up the packet the sample is in, which is not sent before it is full.
        if answer.number == lastNumber { write(frames: ALACFrame.framesPerPacket) }
        XCTAssertTrue(wait { receiver.blocks.contains { $0.marks.contains { $0.value == answer.number } } },
                      "sample \(answer.number) never arrived", line: line)
        let frame = try XCTUnwrap(receiver.blocks.flatMap(\.marks).first { $0.value == answer.number }?.frame)
        let anchor = try XCTUnwrap(receiver.requests("ANCHOR").last { ($0.rtpTime ?? .max) <= frame })
        let next = try XCTUnwrap(anchor.origin) + Double(frame + 1) / Double(ALACFrame.sampleRate)

        XCTAssertGreaterThan(next, answer.asked.lowerBound + answer.latency - 0.001, line: line)
        XCTAssertLessThan(next, answer.asked.upperBound + answer.latency + 0.001, line: line)
    }

    private func startPlaying() {
        write(frames: AirPlaySender.primeFrames)
        XCTAssertTrue(wait { group.latency != nil }, "never started")
    }

    /// Starts and lets everything go out, up to the end of a packet.
    private func startAndRunDry() {
        startPlaying()
        write(frames: ALACFrame.framesPerPacket - AirPlaySender.primeFrames % ALACFrame.framesPerPacket)
        XCTAssertTrue(wait { group.heldFrames == 0 }, "never ran dry")
    }

    func testTheReceiverIsAskedForNoDelayOfItsOwn() throws {
        // A Sonos plays a buffered stream later than its anchor by the delay named here, which no answer knows of.
        let bodies = receiver.requests("SETUP").compactMap { $0.body as? [String: Any] }
        let stream = try XCTUnwrap(bodies.compactMap { $0["streams"] as? [[String: Any]] }.first?.first)
        XCTAssertEqual(stream["type"] as? Int, 103)
        XCTAssertNil(stream["latencyMin"])
        XCTAssertNil(stream["latencyMax"])
    }

    func testThereIsNoAnswerUntilTheBufferedAudioGoesOut() {
        XCTAssertNil(group.latency)
        write(frames: AirPlaySender.primeFrames - 1)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertNil(group.latency)

        write(frames: 1)
        XCTAssertTrue(wait { group.latency != nil })
    }

    func testEveryAnswerDuringSteadyWritingIsWhenTheSampleIsHeard() throws {
        // An answer holds as long as writing goes on without a gap that uses up what is buffered. Whether it
        // did is read from the test's own clock alone, so a wrong answer cannot pass for a slow machine.
        var behind: [Double] = []
        for attempt in 0..<5 {
            if attempt > 0 {
                closeGroup()
                try openGroup()
            }
            startPlaying()
            // Every write ends with a packet. The rest of one would wait for the next write.
            write(frames: ALACFrame.framesPerPacket - AirPlaySender.primeFrames % ALACFrame.framesPerPacket)

            let began = clockNow
            let answers = try answersWhilstWriting(for: 1)
            let late = answers.enumerated().map { index, answer in
                answer.asked.upperBound - began - Double(index) * ALACFrame.packetDuration
            }
            behind.append(try XCTUnwrap(late.max()))
            guard behind[attempt] < Self.mostBehind else { continue }
            for answer in answers { try assertHeard(answer) }
            return
        }
        XCTFail("the machine never wrote steadily, but fell behind by \(behind) seconds")
    }

    func testTheAnswerIsRightWhenAudioArrivesJustBeforeSilenceWouldGoOut() throws {
        startAndRunDry()
        var answers: [Answer] = []
        // The gaps use up the lead, and an answer from right before a fresh timeline does not hold.
        while answers.count < 80, answers.last.map({ $0.latency > 1 }) ?? true {
            // About as long as the group waits for audio before it sends silence.
            Thread.sleep(forTimeInterval: Double.random(in: 0.028...0.036))
            answers.append(try ask(afterWriting: ALACFrame.framesPerPacket))
        }
        for answer in answers { try assertHeard(answer) }
    }

    func testBufferedAudioCountsAndDiscardedAudioDoesNot() throws {
        startPlaying()
        let short = try ask(afterWriting: 1)
        let long = try ask(afterWriting: 44_100)
        XCTAssertEqual(long.latency - short.latency, 1, accuracy: 0.02)

        _ = group.discardHeldAudio()
        XCTAssertNil(group.latency)
        startPlaying()
        let after = try ask(afterWriting: 441)

        XCTAssertLessThan(after.latency, long.latency - 0.9)
        try assertHeard(after)
    }

    func testAudioAfterADiscardAndAPauseHasNoHolesAndTheSameLatency() throws {
        // Pieces that come so late that the buffer runs out leave holes, and rightly so.
        var behind: [Double] = []
        for attempt in 0..<5 {
            if attempt > 0 {
                closeGroup()
                try openGroup()
            }
            behind.append(try discardPauseAndWriteAgain())
            if behind[attempt] < Self.mostBehind { return }
        }
        XCTFail("the machine never wrote steadily, but fell behind by \(behind) seconds")
    }

    /// @returns How far writing fell behind at most. From ``mostBehind`` on, nothing was checked.
    private func discardPauseAndWriteAgain() throws -> Double {
        startPlaying()
        let before = try XCTUnwrap(group.latency)
        _ = group.discardHeldAudio()
        Thread.sleep(forTimeInterval: 1)

        // A player hands over about this much at a time.
        let packets = 10, pieces = 50
        let first = lastNumber + 1
        let began = clockNow
        func due(_ piece: Int) -> Double { began + Double(piece * packets) * ALACFrame.packetDuration }
        var late: [Double] = []
        for piece in 0..<pieces {
            Thread.sleep(forTimeInterval: max(0, due(piece) - clockNow))
            for _ in 0..<packets { write(frames: ALACFrame.framesPerPacket) }
            late.append(clockNow - due(piece))
        }
        let last = lastNumber
        let asked = clockNow
        let after = try XCTUnwrap(group.latency)
        let answered = clockNow
        let behind = try XCTUnwrap(late.max())
        guard behind < Self.mostBehind else { return behind }

        // Counted from when the last piece was due, so it does not matter how late the question was.
        XCTAssertGreaterThan(after + answered - due(pieces - 1), before - 0.25)
        // The whole lead, what is gathered first, and the piece that completed it. Audio starts to go out
        // with that piece, so its delay stays in the latency once the later pieces are on time again.
        let completing = (AirPlaySender.primeFrames - 1) / (packets * ALACFrame.framesPerPacket)
        let most = AirPlaySender.primeFrames + packets * ALACFrame.framesPerPacket
        XCTAssertLessThan(after + asked - due(pieces - 1),
                          AirPlaySender.anchorLead + Double(most) / Double(ALACFrame.sampleRate)
                              + late[completing] + 0.001)

        XCTAssertTrue(wait { receiver.blocks.contains { $0.marks.contains { $0.value == last } } })
        let frames = receiver.blocks.flatMap(\.marks).filter { $0.value >= first }.map(\.frame)
        XCTAssertEqual(frames.count, pieces * packets)
        for (one, next) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(Int(next) - Int(one), ALACFrame.framesPerPacket)
        }
        XCTAssertEqual(receiver.requests("ANCHOR").count, 1)
        return behind
    }

    func testTheAnswerIsRightAfterAnUnderrun() throws {
        startPlaying()
        XCTAssertTrue(wait { group.heldFrames < ALACFrame.framesPerPacket })
        Thread.sleep(forTimeInterval: 0.3)

        try assertHeard(try ask(afterWriting: 4_410))
    }

    func testTheAnswerFollowsAFreshTimeline() throws {
        startPlaying()
        Thread.sleep(forTimeInterval: 0.3)
        try group.reanchor()

        try assertHeard(try ask(afterWriting: 441))
    }

    /// Writes whole packets as fast as they are played and asks after each. A sleep that takes too long, by
    /// 60 milliseconds each on the macOS runner, is made up for by the writes after it.
    private func answersWhilstWriting(for duration: TimeInterval) throws -> [Answer] {
        let began = clockNow
        return try (0..<Int(duration / ALACFrame.packetDuration)).map { index in
            Thread.sleep(forTimeInterval: max(0, began + Double(index) * ALACFrame.packetDuration - clockNow))
            return try ask(afterWriting: ALACFrame.framesPerPacket)
        }
    }

    func testAGapThatUsesUpTheLeadIsFollowedByAFreshTimeline() throws {
        closeGroup()
        try openGroup(anchorTakes: 0.6)
        startAndRunDry()
        // Silence goes out until too little of the lead is left. Writing starts right after that, whilst the receiver
        // still thinks about the anchor, and has the whole fresh lead for a machine that falls behind.
        XCTAssertTrue(wait { group.latency.map { $0 < 1 } ?? false }, "the gap took nothing off the lead")
        XCTAssertTrue(wait { group.latency.map { $0 > 1.5 } ?? false }, "no fresh timeline")

        let answers = try answersWhilstWriting(for: 2)

        XCTAssertGreaterThan(try XCTUnwrap(answers.map(\.latency).min()), AirPlayGroupSender.leastLead)
        for answer in answers { try assertHeard(answer) }
        XCTAssertEqual(receiver.requests("ANCHOR").count, 2)
    }

    func testAReceiverSlowerThanTheLeadGetsOneFreshTimelineAndNotOneAfterAnother() throws {
        closeGroup()
        try openGroup(anchorTakes: 2.2)
        startPlaying()

        let answers = try answersWhilstWriting(for: 5)

        XCTAssertGreaterThan(try XCTUnwrap(answers.map(\.latency).min()), AirPlaySender.anchorLead)
        XCTAssertEqual(receiver.requests("ANCHOR").count, 2)
        for answer in answers.suffix(100) { try assertHeard(answer) }
    }

    func testALongGapTakesNoMoreTimelinesThanItUsesUp() throws {
        closeGroup()
        try openGroup(anchorTakes: 0.6)
        startAndRunDry()
        Thread.sleep(forTimeInterval: 6)

        // Silence goes out at a quarter of the speed, so the 1.25 seconds above the least lead last for more than one and a half.
        XCTAssertTrue((2...5).contains(receiver.requests("ANCHOR").count))
        XCTAssertTrue(group.isRunning)
    }

    func testThereIsNoAnswerOnceTheGroupIsOver() {
        startPlaying()
        group.close()
        XCTAssertNil(group.latency)
    }
}
