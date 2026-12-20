// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

// Deterministic inputs for pinning encoder output.
enum Corpus {
    struct LCG {
        var state: UInt32
        mutating func next() -> UInt32 { state = state &* 1_103_515_245 &+ 12_345; return state >> 16 }
    }

    static func random(_ count: Int, seed: UInt32) -> [UInt8] {
        var g = LCG(state: seed)
        return (0..<count).map { _ in UInt8(truncatingIfNeeded: g.next()) }
    }

    static func text(_ count: Int, seed: UInt32) -> [UInt8] {
        let words = ["the", "quick", "brown", "fox", "jumps", "over", "lazy", "dog", "deflate", "window",
                     "{\"id\":", "\"name\":", "\"value\":", "true", "false", "null", "1234", "\n"]
        var g = LCG(state: seed)
        var out: [UInt8] = []
        out.reserveCapacity(count + 16)
        while out.count < count {
            out += Array(words[Int(g.next()) % words.count].utf8)
            out.append(0x20)
        }
        return Array(out.prefix(count))
    }

    static var items: [(name: String, bytes: [UInt8])] {
        var mixed: [UInt8] = []
        for i in 0..<64 { mixed += i % 2 == 0 ? random(4096, seed: UInt32(i)) : text(4096, seed: UInt32(i)) }
        return [
            ("empty", []),
            ("zeros64k", [UInt8](repeating: 0, count: 65_536)),
            ("random16k", random(16_384, seed: 7)),
            ("text100k", text(100_000, seed: 3)),
            ("mixed256k", mixed),
        ]
    }

    static func fnv1a(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in bytes { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        return h
    }
}
