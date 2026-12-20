// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes
import Testing

@testable import Deflate

/// The streaming encoder keeps its state across chunks (RFC-0053, Q1–Q3).
@Suite("Stateful streaming encoder")
struct StatefulEncoderTests {
    // MARK: - Q1: one-shot output is unchanged

    /// `Deflate.encode` output from swift-deflate 0.7.0: (input, level, size, FNV-1a 64).
    static let pinned: [(String, Deflate.Encoder.Level, Int, UInt64)] = [
        ("empty", .none, 5, 0xdb1da3aeaa761262),
        ("empty", .fast, 2, 0x835ee07b4ee5316),
        ("empty", .`default`, 2, 0x835ee07b4ee5316),
        ("empty", .best, 2, 0x835ee07b4ee5316),
        ("zeros64k", .none, 65546, 0x542b56e4efaa6480),
        ("zeros64k", .fast, 417, 0xde646b2ee81b495),
        ("zeros64k", .`default`, 79, 0x3507d9983f05d259),
        ("zeros64k", .best, 79, 0x3507d9983f05d259),
        ("random16k", .none, 16389, 0x7648cc5f3c94f97f),
        ("random16k", .fast, 17277, 0xcd78f14ee1e20bf6),
        ("random16k", .`default`, 16389, 0x7648cc5f3c94f97f),
        ("random16k", .best, 16389, 0x7648cc5f3c94f97f),
        ("text100k", .none, 100010, 0xa9e8c8807256d5f3),
        ("text100k", .fast, 27510, 0xd76f0953772e0dba),
        ("text100k", .`default`, 17944, 0x1811e2bc2e84b0ec),
        ("text100k", .best, 17003, 0xce5fdd02b272ee),
        ("mixed256k", .none, 262169, 0x3b49d08efce96d68),
        ("mixed256k", .fast, 174851, 0x73775b7eb9e4ea15),
        ("mixed256k", .`default`, 163531, 0x2c0e50ebd7fdc2c),
        ("mixed256k", .best, 161345, 0xc475bcc804522a3b),
    ]

    @Test("one-shot output is byte-identical to 0.7.0")
    func oneShotIsUnchanged() throws {
        let inputs = Dictionary(uniqueKeysWithValues: Corpus.items.map { ($0.name, $0.bytes) })
        for (name, level, size, hash) in Self.pinned {
            let input = try #require(inputs[name])
            let out = Deflate.encode(Bytes(input), level: level)
            #expect(out.storage.count == size, "\(name) \(level)")
            #expect(Corpus.fnv1a(out.storage) == hash, "\(name) \(level)")
            #expect(try Deflate.inflate(out).storage.elementsEqual(input))
        }
    }

    // MARK: - Q2: streaming round-trips and respects the window

    static let mixed: [UInt8] = {
        var out: [UInt8] = []
        for i in 0..<12 { out += i % 3 == 0 ? Corpus.random(2_000, seed: UInt32(i)) : Corpus.text(4_000, seed: UInt32(i)) }
        return out
    }()

    @Test("streaming round-trips for every chunk size and window", arguments: [1, 7, 1_024, 65_536], 8...15)
    func streamingRoundTrips(chunkSize: Int, windowBits: Int) throws {
        let input = chunkSize < 100 ? Array(Self.mixed.prefix(600)) : Self.mixed
        for (level, across) in [(Deflate.Encoder.Level.fast, true), (.default, true), (.default, false)] {
            var encoder = Deflate.Streaming.Encoder(level: level, windowBits: windowBits, matchAcrossChunks: across)
            var compressed: [UInt8] = []
            var start = 0
            while start < input.count {
                let end = min(start + chunkSize, input.count)
                encoder.update(Bytes(input[start..<end]))
                compressed += encoder.drain().storage
                start = end
            }
            compressed += try encoder.finish().storage
            #expect(try Deflate.inflate(Bytes(compressed)).storage.elementsEqual(input))
        }
    }

    /// Runs a matcher over `input` in chunks the way the encoder does and checks every
    /// match against the whole input. Calls `reset()` before the chunks in `resets`.
    /// Returns the farthest distance seen.
    private static func checkMatches(
        _ input: [UInt8], chunk: Int, window: Int, resets: Set<Int> = [], rebaseThreshold: Int = 1 << 30
    ) -> Int {
        var matcher = WindowMatcher(maxChain: 64, window: window, rebaseThreshold: rebaseThreshold)
        var farthest = 0
        var floor = 0
        var start = 0
        var index = 0
        while start < input.count {
            if resets.contains(index) { matcher.reset(); floor = start }
            let end = min(start + chunk, input.count)
            matcher.append(ContiguousArray(input[start..<end]))
            var pos = start
            while pos < end {
                let (length, distance) = matcher.findMatch(at: pos)
                if length >= WindowMatcher.minMatch {
                    #expect(distance <= window)
                    #expect(pos - distance >= floor)
                    #expect(pos + length <= end)
                    for k in 0..<length where input[pos + k] != input[pos - distance + k] {
                        Issue.record("bad match at \(pos): length \(length), distance \(distance), byte \(k)")
                        return farthest
                    }
                    farthest = max(farthest, distance)
                    for k in 1..<length { matcher.insert(at: pos + k) }
                    pos += length
                } else {
                    pos += 1
                }
            }
            start = end
            index += 1
        }
        return farthest
    }

    /// Repeats at distances from 4 to 20 000 bytes.
    static let repetitive: [UInt8] = {
        let block = Corpus.random(300, seed: 99)
        var out: [UInt8] = []
        for (i, gap) in [4, 100, 300, 1_000, 5_000, 20_000].enumerated() {
            out += block
            out += Corpus.random(gap, seed: UInt32(i))
            out += block
        }
        return out
    }()

    @Test("matches across chunks stay inside the window and are correct", arguments: 8...15)
    func matchesAcrossChunks(windowBits: Int) {
        let farthest = Self.checkMatches(Self.repetitive, chunk: 97, window: 1 << windowBits)
        #expect(farthest <= 1 << windowBits)
        if windowBits > 8 { #expect(farthest > 1 << (windowBits - 1)) }  // reaches into earlier chunks
    }

    @Test("no match reaches before a reset")
    func resetIsAFloor() {
        let input = Self.repetitive + Self.repetitive
        _ = Self.checkMatches(input, chunk: 500, window: 1 << 15, resets: [3, 10, 11, 40])
    }

    @Test("matches stay correct across table rebases")
    func rebase() {
        var input: [UInt8] = []
        for i in 0..<40 { input += i % 2 == 0 ? Array(Self.repetitive[..<9_000]) : Corpus.text(5_000, seed: UInt32(i)) }
        let farthest = Self.checkMatches(input, chunk: 1_000, window: 1 << 12, rebaseThreshold: 1 << 14)
        #expect(farthest > 0)
    }

    // MARK: - Q3: context takeover pays off

    @Test("a repeated message costs a few bytes with takeover, and a full message after reset")
    func takeover() throws {
        let message = Bytes(Corpus.text(1_024, seed: 5))
        for level in [Deflate.Encoder.Level.fast, .default] {
            var encoder = Deflate.Streaming.Encoder(level: level, windowBits: 15, matchAcrossChunks: true)
            encoder.update(message)
            let first = encoder.syncFlush()
            encoder.update(message)
            let second = encoder.syncFlush()
            #expect(first.storage.count > 300)
            // permessage-deflate does not send the 00 00 FF FF tail. `.fast` follows only 8
            // hash-chain links, so on text with many short repeats it can miss the copy
            // 1 KiB back and settle for shorter matches.
            if level == .default {
                #expect(second.storage.count - 4 < 20, "\(second.storage.count)")
            } else {
                #expect(second.storage.count * 4 < first.storage.count, "\(second.storage.count)")
            }

            encoder.reset()
            encoder.update(message)
            let third = encoder.syncFlush()
            #expect(third.storage.count == first.storage.count)

            var decoder = Deflate.Streaming.Decoder()
            for part in [first, second, third] {
                try decoder.update(part)
                #expect(try decoder.drain().storage.elementsEqual(message.storage))
            }
        }
    }

    @Test("by default no match crosses a chunk, so every chunk decodes on its own")
    func chunksIndependentByDefault() throws {
        let message = Corpus.text(1_024, seed: 5)
        var encoder = Deflate.Streaming.Encoder(level: .default, windowBits: 15)
        #expect(!encoder.matchAcrossChunks)
        var sizes: [Int] = []
        for _ in 0..<3 {
            encoder.update(Bytes(message))
            let part = encoder.syncFlush()
            sizes.append(part.storage.count)
            var fresh = Deflate.Streaming.Decoder()
            try fresh.update(part)
            #expect(try fresh.drain().storage.elementsEqual(message))
        }
        #expect(Set(sizes).count == 1, "\(sizes)")
    }

    @Test("after reset every message decodes on its own")
    func resetMessagesStandAlone() throws {
        var encoder = Deflate.Streaming.Encoder(level: .default, windowBits: 15, matchAcrossChunks: true)
        for seed in 0..<6 {
            let message = Corpus.text(700 + 300 * seed, seed: UInt32(seed % 2))
            encoder.update(Bytes(message))
            let part = encoder.syncFlush()
            encoder.reset()
            var fresh = Deflate.Streaming.Decoder()
            try fresh.update(part)
            #expect(try fresh.drain().storage.elementsEqual(message))
        }
    }

    @Test("short blocks may use fixed codes, and still decode")
    func fixedBlocks() throws {
        var encoder = Deflate.Streaming.Encoder(level: .fast)
        var compressed: [UInt8] = []
        for word in ["a", "hello", "hello hello", "{\"id\":1}"] {
            encoder.update(Bytes(Array(word.utf8)))
            let part = encoder.syncFlush().storage
            #expect(part.first.map { $0 & 0b110 } == 0b010)  // BTYPE = 01: fixed
            compressed += part
        }
        compressed += try encoder.finish().storage
        #expect(try Deflate.inflate(Bytes(compressed)).storage.elementsEqual(Array("ahellohello hello{\"id\":1}".utf8)))
    }
}
