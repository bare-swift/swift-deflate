// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import Testing

@testable import Deflate

/// What permessage-deflate (RFC 7692) needs from DEFLATE: sync flush, a limited encoder
/// window, and a decoder that drains per message and keeps its window (RFC-0052 P1).
@Suite("Sync flush, window bits, drain")
struct PerMessageTests {
    private static func bytes(_ hex: String) -> Bytes {
        var out: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return Bytes(out)
    }

    private static func bytes(_ string: String, utf8: Void = ()) -> Bytes { Bytes(Array(string.utf8)) }

    /// zlib's `Z_SYNC_FLUSH` tail.
    private static let tail: [UInt8] = [0x00, 0x00, 0xFF, 0xFF]

    // MARK: - Sync flush

    @Test("stored sync flush is byte-identical to zlib")
    func storedSyncFlushMatchesZlib() {
        // Python: c = zlib.compressobj(0, zlib.DEFLATED, -15); c.compress(b"hello") + c.flush(zlib.Z_SYNC_FLUSH)
        var encoder = Deflate.Streaming.Encoder(level: .none)
        encoder.update(Self.bytes("hello", utf8: ()))
        let flushed = encoder.syncFlush()
        #expect(Array(flushed.storage) == Array(Self.bytes("000500faff68656c6c6f000000ffff").storage))
    }

    @Test("every level's sync flush ends in 00 00 FF FF and decodes alone", arguments: [
        Deflate.Encoder.Level.none, .fast, .default, .best,
    ])
    func syncFlushDecodes(level: Deflate.Encoder.Level) throws {
        let message = Array(String(repeating: "permessage-deflate ", count: 50).utf8)
        var encoder = Deflate.Streaming.Encoder(level: level)
        encoder.update(Bytes(message))
        let flushed = Array(encoder.syncFlush().storage)
        #expect(Array(flushed.suffix(4)) == Self.tail)

        var decoder = Deflate.Streaming.Decoder()
        decoder.update(Bytes(flushed))
        #expect(Array(try decoder.drain().storage) == message)
    }

    @Test("sync flush with nothing pending is the five-byte empty block")
    func emptySyncFlush() {
        var encoder = Deflate.Streaming.Encoder()
        #expect(Array(encoder.syncFlush().storage) == [0x00] + Self.tail)
    }

    @Test("sync flushes then finish form one valid stream")
    func flushesThenFinish() throws {
        var encoder = Deflate.Streaming.Encoder()
        var stream: [UInt8] = []
        for part in ["one ", "two ", "three"] {
            encoder.update(Self.bytes(part, utf8: ()))
            stream += encoder.syncFlush().storage
        }
        stream += try encoder.finish().storage
        #expect(String(decoding: try Deflate.inflate(Bytes(stream)).storage, as: UTF8.self) == "one two three")
    }

    @Test("sync flush after finish returns nothing")
    func syncFlushAfterFinish() throws {
        var encoder = Deflate.Streaming.Encoder()
        _ = try encoder.finish()
        #expect(encoder.syncFlush().storage.isEmpty)
    }

    // MARK: - Window bits

    /// Input with repeats at distances from 4 to 20 000 bytes.
    private static let repetitive: [UInt8] = {
        var generator = SplitMix(seed: 7)
        let block = (0..<300).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
        var out: [UInt8] = []
        for gap in [4, 100, 300, 1_000, 5_000, 20_000] {
            out += block
            out += (0..<gap).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
            out += block
        }
        return out
    }()

    @Test("matches never reach past the window", arguments: 8...15)
    func matchesStayInsideTheWindow(windowBits: Int) {
        var matcher = Matcher(ContiguousArray(Self.repetitive), maxChain: 4096, window: 1 << windowBits)
        var farthest = 0
        for position in Self.repetitive.indices {
            let (length, distance) = matcher.findMatch(at: position)
            if length >= Matcher.minMatch { farthest = max(farthest, distance) }
        }
        #expect(farthest <= 1 << windowBits)
        if windowBits > 8 { #expect(farthest > 1 << (windowBits - 1)) }  // the window is used (the data has no repeat under 304 bytes)
    }

    @Test("an encoder with a small window still round-trips", arguments: [8, 9, 12, 15])
    func smallWindowRoundTrips(windowBits: Int) throws {
        var encoder = Deflate.Streaming.Encoder(level: .best, windowBits: windowBits)
        encoder.update(Bytes(Self.repetitive))
        let compressed = try encoder.finish()
        #expect(Array(try Deflate.inflate(compressed).storage) == Self.repetitive)
    }

    @Test("window bits are clamped to 8...15")
    func windowBitsClamp() {
        #expect(Deflate.Streaming.Encoder(windowBits: 3).windowBits == 8)
        #expect(Deflate.Streaming.Encoder(windowBits: 20).windowBits == 15)
        #expect(Deflate.Streaming.Encoder().windowBits == 15)
    }

    // MARK: - Drain

    @Test("drain keeps the window across messages (context takeover, zlib vectors)")
    func contextTakeoverAcrossMessages() throws {
        // Python: one compressobj(6, DEFLATED, -15), each message followed by flush(Z_SYNC_FLUSH).
        // The second message refers back into the first; zlib fails to decode it alone.
        let first = Self.bytes("f248cdc9c9d751f040a1ca53938af393b3534b1401000000ffff")
        let second = Self.bytes("f2c02bad90989e9899a708000000ffff")
        var decoder = Deflate.Streaming.Decoder()
        decoder.update(first)
        #expect(String(decoding: try decoder.drain().storage, as: UTF8.self) == "Hello, Hello, Hello, websocket!")
        decoder.update(second)
        #expect(String(decoding: try decoder.drain().storage, as: UTF8.self) == "Hello, Hello, Hello, websocket again!")

        var alone = Deflate.Streaming.Decoder()
        alone.update(second)
        #expect(throws: DeflateError.invalidDistance) { try alone.drain() }
    }

    @Test("reset forgets the window (no context takeover)")
    func resetForgetsTheWindow() throws {
        var decoder = Deflate.Streaming.Decoder()
        decoder.update(Self.bytes("f248cdc9c9d751f040a1ca53938af393b3534b1401000000ffff"))
        _ = try decoder.drain()
        decoder.reset()
        decoder.update(Self.bytes("f2c02bad90989e9899a708000000ffff"))
        #expect(throws: DeflateError.invalidDistance) { try decoder.drain() }
    }

    @Test("drain returns only new output, byte by byte, and the window stays 32 KiB")
    func drainReturnsOnlyNewOutput() throws {
        let messages = (0..<20).map { index in
            Array(String(repeating: "message \(index) ", count: 400).utf8)
        }
        var encoder = Deflate.Streaming.Encoder()
        var decoder = Deflate.Streaming.Decoder()
        for message in messages {
            encoder.update(Bytes(message))
            var decoded: [UInt8] = []
            for byte in encoder.syncFlush().storage {
                decoder.update(Bytes([byte]))
                decoded += try decoder.drain().storage
            }
            #expect(decoded == message)
            #expect(decoder.windowCount <= StreamingInflater.windowSize)
        }
    }

    @Test("drain after a decode error keeps throwing it")
    func drainRethrows() {
        var decoder = Deflate.Streaming.Decoder()
        decoder.update(Bytes([0x07]))  // BTYPE = 11, reserved
        #expect(throws: DeflateError.reservedBlockType) { try decoder.drain() }
        #expect(throws: DeflateError.reservedBlockType) { try decoder.drain() }
        #expect(throws: DeflateError.reservedBlockType) { try decoder.finish() }
    }

    // MARK: - Output limit

    /// A fixed-Huffman block of one literal then `count` copies of (length 258, distance 1):
    /// 13 bits of input for every 258 bytes of output.
    private static func bomb(matches count: Int) -> Bytes {
        var writer = BitWriter()
        func code(_ value: UInt32, bits: Int) {  // Huffman codes go most significant bit first
            for shift in stride(from: bits - 1, through: 0, by: -1) { writer.writeBits((value >> UInt32(shift)) & 1, count: 1) }
        }
        writer.writeBits(0, count: 1)  // BFINAL = 0: the stream never ends
        writer.writeBits(1, count: 2)  // BTYPE = 01, fixed Huffman
        code(0x30, bits: 8)  // literal 0
        for _ in 0..<count {
            code(0xC5, bits: 8)  // length code 285: 258
            code(0, bits: 5)  // distance code 0: 1
        }
        return writer.drain()
    }

    @Test("maxOutput stops a stream that expands past it, while decoding")
    func outputLimitStopsBombs() {
        // 64 KiB of input that would decode to over 10 MiB; the limit is 1 MiB.
        let input = Self.bomb(matches: 40_000)
        #expect(input.storage.count < 70_000)
        var decoder = Deflate.Streaming.Decoder(maxOutput: 1 << 20)
        decoder.update(input)
        #expect(throws: DeflateError.outputTooLarge) { try decoder.drain() }
    }

    @Test("maxOutput counts only output not yet drained")
    func outputLimitCountsPendingOutput() throws {
        var encoder = Deflate.Streaming.Encoder()
        var decoder = Deflate.Streaming.Decoder(maxOutput: 1_000)
        for _ in 0..<10 {
            encoder.update(Bytes([UInt8](repeating: 0x61, count: 900)))
            decoder.update(encoder.syncFlush())
            #expect(try decoder.drain().storage.count == 900)
        }
        encoder.update(Bytes([UInt8](repeating: 0x61, count: 1_001)))
        decoder.update(encoder.syncFlush())
        #expect(throws: DeflateError.outputTooLarge) { try decoder.drain() }
    }
}

/// A small deterministic generator for test data.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

extension Deflate.Streaming.Decoder {
    /// How many bytes of output the decoder keeps as its window.
    var windowCount: Int { inflaterOutputCount }
}
