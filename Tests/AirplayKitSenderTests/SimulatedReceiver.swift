//
//  SimulatedReceiver.swift
//  A speaker on the loopback address, as far as a group sender can see one.
//
//  Copyright © 2026 LAYERED. All rights reserved.
//

import BigInt
import Crypto
import Foundation
@testable import AirplayKitSender

#if canImport(Glibc)
import Glibc
private let streamKind = Int32(SOCK_STREAM.rawValue)
private let datagramKind = Int32(SOCK_DGRAM.rawValue)
private let quietly = Int32(MSG_NOSIGNAL)
#else
import Darwin
private let streamKind = SOCK_STREAM
private let datagramKind = SOCK_DGRAM
private let quietly: Int32 = 0
#endif

/// Opens a socket on a loopback port the system picks.
private func openSocket(_ kind: Int32) throws -> (handle: Int32, port: UInt16) {
    let handle = socket(AF_INET, kind, 0)
    guard handle >= 0 else { throw TCPFailure.socketCouldNotBeOpened }

    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ready = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(handle, $0, length) == 0 && getsockname(handle, $0, &length) == 0
        }
    }
    guard ready else { closeSocket(handle); throw TCPFailure.socketCouldNotBeOpened }

    return (handle, UInt16(bigEndian: address.sin_port))
}

private func closeSocket(_ handle: Int32) {
    #if canImport(Glibc)
    _ = Glibc.close(handle)
    #else
    _ = Darwin.close(handle)
    #endif
}

private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

/**
 The receiver's side of pairing, the encrypted control connection, the event
 channel and the buffered audio port.

 It answers everything with 200 unless ``answer`` says otherwise. It says nothing
 about how a real speaker decides, only what the sender does with such an answer.
 */
final class SimulatedReceiver {
    /// One request after pairing. `ANCHOR` and `PAUSE` are the two uses of SETRATEANCHORTIME.
    struct Request {
        let name: String
        let body: Any?
        let status: Int
        let at: TimeInterval

        var rtpTime: UInt32? { (field("rtpTime") as? Int).map { UInt32(truncatingIfNeeded: $0) } }

        /// Where the anchor's timeline has its frame zero, which is the same for every
        /// anchor on one timeline.
        var origin: Double? {
            guard let seconds = field("networkTimeSecs") as? Int,
                  let fraction = field("networkTimeFrac") as? Int64, let rtpTime else { return nil }
            return Double(seconds) + Double(UInt64(bitPattern: fraction)) / 18_446_744_073_709_551_616
                - Double(rtpTime) / Double(ALACFrame.sampleRate)
        }

        private func field(_ name: String) -> Any? { (body as? [String: Any])?[name] }
    }

    struct Block {
        let sequence: UInt32
        let timestamp: UInt32
        let nonce: UInt64
        let opened: Bool
        let at: TimeInterval

        /// The left samples that are not silent, by the frame of the timeline they sit on.
        let marks: [(frame: UInt32, value: Int16)]
    }

    let id: String
    let port: UInt16
    var endpoint: AirPlayGroupSender.Endpoint { .init(id: id, host: "127.0.0.1", port: port) }

    private let answer: (String) -> Int
    private let control: Int32
    private let events: (handle: Int32, port: UInt16)
    private let audio: (handle: Int32, port: UInt16)
    private let lock = NSLock()
    private var connections: Set<Int32> = []
    private var seenRequests: [Request] = []
    private var seenBlocks: [Block] = []
    private var readsAudio = true
    private var answersControl = true
    private var alive = true

    /**
     @param answer The status for a request, by name. Runs on the receiver's own
     thread before the answer goes out, so it can also take its time.
     */
    init(_ id: String, answer: @escaping (String) -> Int = { _ in 200 }) throws {
        self.id = id
        self.answer = answer
        let opened = try openSocket(streamKind)
        control = opened.handle
        port = opened.port
        events = try openSocket(streamKind)
        audio = try openSocket(streamKind)

        // Small, so that a receiver that stops reading is noticed soon.
        var small: Int32 = 8 * 1024
        setsockopt(audio.handle, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))

        accept(on: control) { try $0.serveControl($1) }
        accept(on: events.handle) { while !(try $0.read($1)).isEmpty {} }
        accept(on: audio.handle) { try $0.takeAudio($1) }
    }

    var requests: [Request] { locked { seenRequests } }
    var blocks: [Block] { locked { seenBlocks } }
    func requests(_ name: String) -> [Request] { requests.filter { $0.name == name } }

    /// Leaves what arrives on the audio connection in the socket.
    func stopReadingAudio() { locked { readsAudio = false } }

    /// Takes requests and never answers them.
    func stopAnswering() { locked { answersControl = false } }

    /// Drops every connection, as a speaker does that lost its power.
    func hangUp() {
        locked {
            alive = false
            for handle in connections.union([control, events.handle, audio.handle]) {
                shutdown(handle, Int32(SHUT_RDWR))
            }
        }
    }

    // MARK: - Private

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func accept(on listener: Int32,
                        serving serve: @escaping (SimulatedReceiver, Int32) throws -> Void) {
        listen(listener, 4)
        Thread.detachNewThread { [self] in
            while locked({ alive }) {
                // Polled, because a shutdown does not wake `accept` on every platform.
                var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, 50) > 0 else { continue }
                #if canImport(Glibc)
                let handle = Glibc.accept(listener, nil, nil)
                #else
                let handle = Darwin.accept(listener, nil, nil)
                var on: Int32 = 1
                setsockopt(handle, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                #endif
                guard handle >= 0 else { break }
                locked { _ = connections.insert(handle) }
                Thread.detachNewThread { [self] in
                    try? serve(self, handle)
                    locked { _ = connections.remove(handle); closeSocket(handle) }
                }
            }
            closeSocket(listener)
        }
    }

    private func read(_ handle: Int32) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 8 * 1024)
        let count = recv(handle, &bytes, bytes.count, 0)
        guard count > 0 else { throw TCPFailure.connectionClosed }
        return Data(bytes[..<count])
    }

    private func write(_ bytes: Data, to handle: Int32) {
        _ = bytes.withUnsafeBytes { send(handle, $0.baseAddress, bytes.count, quietly) }
    }

    private func serveControl(_ handle: Int32) throws {
        var pairing = PairingReceiver()
        var channels: (read: EncryptedChannel, write: EncryptedChannel)?
        var arrived = Data()
        var plain = Data()

        while true {
            arrived += try read(handle)
            if channels == nil {
                plain += arrived
                arrived = Data()
            } else {
                while let frame = try channels!.read.open(arrived) {
                    plain += frame.message
                    arrived = Data(arrived.dropFirst(frame.consumed))
                }
            }

            while let request = Self.request(in: &plain) {
                if request.method == "POST" {
                    let status = answer("PAIR")
                    let body = status == 200 ? pairing.answer(request.body) : Data()
                    record("PAIR", nil, status)
                    write(Self.reply(status, request.sequence, body), to: handle)
                    if let keys = pairing.keys {
                        channels = (EncryptedChannel(key: keys.controlWrite),
                                    EncryptedChannel(key: keys.controlRead))
                        locked { audioKey = SymmetricKey(data: keys.audio) }
                    }
                    continue
                }

                let body = try? PropertyListSerialization.propertyList(from: request.body, format: nil)
                var name = request.method
                if name == "SETRATEANCHORTIME" {
                    name = (body as? [String: Any])?["rate"] as? Int == 1 ? "ANCHOR" : "PAUSE"
                }
                while !locked({ answersControl }) {
                    guard locked({ alive }) else { return }
                    Thread.sleep(forTimeInterval: 0.02)
                }
                let status = answer(name)
                record(name, body, status)
                var out = Data()
                switch name {
                case "GET": out = try Session.encoded(["name": id])
                case "GET_PARAMETER": out = Data("volume: -15.0\r\n".utf8)
                case "SETUP" where (body as? [String: Any])?["streams"] != nil:
                    out = try Session.encoded(["streams": [["dataPort": Int(audio.port), "streamID": 1]]])
                case "SETUP": out = try Session.encoded(["eventPort": Int(events.port)])
                default: break
                }
                write(try channels!.write.seal(Self.reply(status, request.sequence, out)), to: handle)
            }
        }
    }

    private var audioKey: SymmetricKey?

    private func record(_ name: String, _ body: Any?, _ status: Int) {
        locked { seenRequests.append(Request(name: name, body: body, status: status, at: uptime)) }
    }

    private func takeAudio(_ handle: Int32) throws {
        var held = Data()
        while true {
            while !locked({ readsAudio }) {
                guard locked({ alive }) else { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            held += try read(handle)
            while held.count >= 2 {
                let bytes = [UInt8](held.prefix(2))
                let length = Int(bytes[0]) << 8 | Int(bytes[1])
                guard held.count >= length else { break }
                note([UInt8](held.prefix(length).dropFirst(2)))
                held = Data(held.dropFirst(length))
            }
        }
    }

    private func note(_ block: [UInt8]) {
        func number(_ range: Range<Int>) -> UInt64 { block[range].reduce(0) { $0 << 8 | UInt64($1) } }
        let end = block.count
        let nonce = block[(end - 8)...].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let key = locked { audioKey! }
        let sealed = try? ChaChaPoly.SealedBox(
            nonce: .init(data: Data(repeating: 0, count: 4) + Data(block[(end - 8)...])),
            ciphertext: Data(block[12..<(end - 24)]), tag: Data(block[(end - 24)..<(end - 8)]))
        let payload = sealed.flatMap {
            try? ChaChaPoly.open($0, using: key, authenticating: Data(block[4..<12]))
        }
        let timestamp = UInt32(number(4..<8))
        let marks = Self.leftSamples(in: [UInt8](payload ?? Data())).enumerated()
            .filter { $0.element != 0 }
            .map { (frame: timestamp &+ UInt32($0.offset), value: $0.element) }
        let taken = Block(sequence: UInt32(number(0..<4)) & 0x7F_FFFF, timestamp: timestamp,
                          nonce: nonce, opened: payload != nil, at: uptime, marks: marks)
        locked { seenBlocks.append(taken) }
    }

    /// Reads the left channel of an uncompressed ALAC frame, whose samples begin after 23 bits.
    private static func leftSamples(in payload: [UInt8]) -> [Int16] {
        guard payload.count >= 7 else { return [] }
        return stride(from: 2, to: payload.count - 4, by: 4).map { at in
            let bits = UInt32(payload[at]) << 16 | UInt32(payload[at + 1]) << 8 | UInt32(payload[at + 2])
            return Int16(bitPattern: UInt16(truncatingIfNeeded: bits >> 1))
        }
    }

    private static func request(in bytes: inout Data) -> (method: String, sequence: String, body: Data)? {
        guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        func header(_ name: String) -> String? {
            lines.first { $0.lowercased().hasPrefix(name + ":") }?
                .dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
        }
        let length = header("content-length").flatMap { Int($0) } ?? 0
        guard bytes.distance(from: end.upperBound, to: bytes.endIndex) >= length else { return nil }
        let body = Data(bytes[end.upperBound...].prefix(length))
        bytes = Data(bytes[end.upperBound...].dropFirst(length))
        return (String(lines[0].prefix { $0 != " " }), header("cseq") ?? "0", body)
    }

    private static func reply(_ status: Int, _ sequence: String, _ body: Data) -> Data {
        Data("RTSP/1.0 \(status) \(status == 200 ? "OK" : "Refused")\r\nCSeq: \(sequence)\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
    }
}

/// The accessory's half of transient pairing. It takes the sender's proof on trust.
private struct PairingReceiver {
    private(set) var keys: SessionKeys?

    private static let salt = Data(repeating: 7, count: 16)
    private static let secret = BigUInt(0x1234_5678)
    private static let verifier: BigUInt = {
        let credentials = hash(Data("\(SRPClient.userName):\(SRPClient.transientPassword)".utf8))
        return SRPGroup.generator.power(BigUInt(hash(salt + credentials)), modulus: SRPGroup.modulus)
    }()
    private static let publicValue: BigUInt = {
        let multiplier = BigUInt(hash(SRPGroup.padded(SRPGroup.modulus) + SRPGroup.padded(SRPGroup.generator)))
        let power = SRPGroup.generator.power(secret, modulus: SRPGroup.modulus)
        return (multiplier * verifier + power) % SRPGroup.modulus
    }()

    private static func hash(_ data: Data) -> Data { Data(SHA512.hash(data: data)) }

    mutating func answer(_ body: Data) -> Data {
        let items = HomeKitTLV.decode(body) ?? []
        guard let sent = items.value(for: .publicKey), let proof = items.value(for: .proof) else {
            return HomeKitTLV.encode([.init(.state, Data([2])), .init(.salt, Self.salt),
                                      .init(.publicKey, SRPGroup.padded(Self.publicValue))])
        }
        let sender = BigUInt(sent)
        let scrambler = BigUInt(Self.hash(SRPGroup.padded(sender) + SRPGroup.padded(Self.publicValue)))
        let base = sender * Self.verifier.power(scrambler, modulus: SRPGroup.modulus) % SRPGroup.modulus
        let key = Self.hash(base.power(Self.secret, modulus: SRPGroup.modulus).serialize())
        keys = SessionKeys(secret: key)
        return HomeKitTLV.encode([.init(.state, Data([4])),
                                  .init(.proof, Self.hash(sender.serialize() + proof + key))])
    }
}

/**
 What the receivers do on the PTP ports.

 One for a whole test, since every simulated receiver has the same address and
 the sender tells its timing peers apart by address.
 */
final class SimulatedTimingPeer {
    private let event: (handle: Int32, port: UInt16)
    private let general: (handle: Int32, port: UInt16)
    private let lock = NSLock()
    private var syncTimes: [TimeInterval] = []
    private var rivalUntil: TimeInterval?
    private var alive = true

    var ports: PTPGrandmaster.Ports {
        .init(event: 0, general: 0, peerEvent: event.port, peerGeneral: general.port)
    }

    init() throws {
        event = try openSocket(datagramKind)
        general = try openSocket(datagramKind)
        Thread.detachNewThread { [self] in run() }
    }

    /// Announces a clock of its own for a while and only then follows the sender's.
    func contest(for duration: TimeInterval) {
        lock.lock()
        rivalUntil = uptime + duration
        lock.unlock()
    }

    /// How many Sync messages arrived after a moment.
    func syncs(since moment: TimeInterval) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return syncTimes.filter { $0 > moment }.count
    }

    func close() {
        lock.lock()
        alive = false
        lock.unlock()
    }

    private func run() {
        var senderEvent = sockaddr_in()
        var senderGeneral = sockaddr_in()
        var nextMessage: TimeInterval = 0
        var sequence: UInt16 = 0

        while true {
            lock.lock()
            let running = alive
            let rival = rivalUntil
            lock.unlock()
            guard running else { break }

            var waiting = [pollfd(fd: event.handle, events: Int16(POLLIN), revents: 0),
                           pollfd(fd: general.handle, events: Int16(POLLIN), revents: 0)]
            poll(&waiting, 2, 20)
            if waiting[0].revents != 0, receive(event.handle, from: &senderEvent) == 0 {
                lock.lock()
                syncTimes.append(uptime)
                lock.unlock()
            }
            if waiting[1].revents != 0 { _ = receive(general.handle, from: &senderGeneral) }

            guard let rival, uptime >= nextMessage else { continue }
            nextMessage = uptime + 0.1
            sequence &+= 1
            if uptime < rival {
                send(PTPWire.announce(clockID: 0x1122_3344_5566_7788, sequence: sequence),
                     on: general.handle, to: senderGeneral)
            } else {
                var request = PTPWire.sync(clockID: 0x1122_3344_5566_7788, sequence: sequence)
                request[0] = 0x11
                send(request, on: event.handle, to: senderEvent)
            }
        }
        closeSocket(event.handle)
        closeSocket(general.handle)
    }

    /// Takes one message and returns its type.
    private func receive(_ handle: Int32, from source: inout sockaddr_in) -> UInt8? {
        var bytes = [UInt8](repeating: 0, count: 256)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &source) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(handle, &bytes, bytes.count, 0, $0, &length)
            }
        }
        return count > 0 ? bytes[0] & 0x0F : nil
    }

    private func send(_ packet: Data, on handle: Int32, to destination: sockaddr_in) {
        guard destination.sin_port != 0 else { return }
        var destination = destination
        _ = packet.withUnsafeBytes { bytes in
            withUnsafePointer(to: &destination) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(handle, bytes.baseAddress, bytes.count, 0,
                           $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}
