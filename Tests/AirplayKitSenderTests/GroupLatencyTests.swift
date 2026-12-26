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

    func testThereIsNoAnswerUntilTheBufferedAudioGoesOut() {
        XCTAssertNil(group.latency)
        write(frames: AirPlaySender.primeFrames - 1)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertNil(group.latency)

        write(frames: 1)
        XCTAssertTrue(wait { group.latency != nil })
    }

    func testEveryAnswerDuringSteadyWritingIsWhenTheSampleIsHeard() throws {
        startPlaying()
        // Every write ends with a packet. The rest of one would wait for the next write, which a busy machine delays.
        write(frames: ALACFrame.framesPerPacket - AirPlaySender.primeFrames % ALACFrame.framesPerPacket)
        let answers = try (0..<100).map { _ in
            Thread.sleep(forTimeInterval: 0.01)
            return try ask(afterWriting: ALACFrame.framesPerPacket)
        }
        for answer in answers { try assertHeard(answer) }
    }

    func testTheAnswerIsRightWhenAudioArrivesJustBeforeSilenceWouldGoOut() throws {
        startPlaying()
        _ = group.discardHeldAudio()
        let answers = try (0..<80).map { _ in
            // About as long as the group waits for audio before it sends silence.
            Thread.sleep(forTimeInterval: Double.random(in: 0.028...0.036))
            return try ask(afterWriting: ALACFrame.framesPerPacket)
        }
        for answer in answers { try assertHeard(answer) }
    }

    func testBufferedAudioCountsAndDiscardedAudioDoesNot() throws {
        startPlaying()
        let short = try ask(afterWriting: 1)
        let long = try ask(afterWriting: 44_100)
        XCTAssertEqual(long.latency - short.latency, 1, accuracy: 0.02)

        _ = group.discardHeldAudio()
        let after = try ask(afterWriting: 441)

        XCTAssertLessThan(after.latency, short.latency)
        try assertHeard(after)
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

    /// Writes whole packets as fast as they are played and asks after each.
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
        startPlaying()
        _ = group.discardHeldAudio()
        Thread.sleep(forTimeInterval: 2.3)
        write(frames: ALACFrame.framesPerPacket)
        Thread.sleep(forTimeInterval: 0.05)

        let answers = try answersWhilstWriting(for: 3)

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
        startPlaying()
        _ = group.discardHeldAudio()
        Thread.sleep(forTimeInterval: 6)

        // Silence goes out at a quarter of the speed, so a lead of 1.75 seconds lasts for more than two.
        XCTAssertTrue((2...4).contains(receiver.requests("ANCHOR").count))
        XCTAssertTrue(group.isRunning)
    }

    func testThereIsNoAnswerOnceTheGroupIsOver() {
        startPlaying()
        group.close()
        XCTAssertNil(group.latency)
    }
}
