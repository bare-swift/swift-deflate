// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

/// Constructs canonical Huffman codes from symbol frequencies.
/// Implements the "package-merge" length-limiting algorithm (Larmore &
/// Hirschberg, 1990) so the resulting code-length array never exceeds
/// `maxBits`.
enum HuffmanEncoder {
    /// One entry of a package-merge list: a leaf (`symbol >= 0`) or a package of two
    /// entries of the level below (`symbol == -1`).
    private struct Node {
        var weight: Int
        var symbol: Int
    }

    /// Build code lengths for an alphabet given symbol frequencies.
    /// Symbols with frequency 0 get length 0 (excluded from the code).
    /// The output array has `frequencies.count` entries; lengths are
    /// guaranteed ≤ `maxBits`.
    ///
    /// Each level's merged list is kept as leaves and package markers. Packages are
    /// always formed from consecutive pairs at the front of the level below, so the
    /// lengths are counted top-down: if the chosen prefix of a level holds `p`
    /// packages, they are the first `2p` entries of the level below.
    static func buildLengths(frequencies: [Int], maxBits: Int) -> [Int] {
        var lengths = [Int](repeating: 0, count: frequencies.count)
        var active: [(freq: Int, sym: Int)] = []
        for (sym, f) in frequencies.enumerated() where f > 0 {
            active.append((f, sym))
        }
        switch active.count {
        case 0:
            return lengths
        case 1:
            lengths[active[0].sym] = 1
            return lengths
        default:
            break
        }

        // Stable sort, as before: equal frequencies keep symbol order.
        let leaves: [Node] = active
            .sorted { $0.freq < $1.freq }
            .map { Node(weight: $0.freq, symbol: $0.sym) }

        var levels: [[Node]] = [leaves]
        levels.reserveCapacity(maxBits)
        for _ in 1..<maxBits {
            let last = levels[levels.count - 1]
            var merged: [Node] = []
            merged.reserveCapacity(leaves.count + last.count / 2)
            // Merge `leaves` with the packages of `last`, taking the leaf on ties.
            var i = 0
            var j = 0
            let packageCount = last.count / 2
            while i < leaves.count || j < packageCount {
                if j < packageCount {
                    let w = last[2 * j].weight + last[2 * j + 1].weight
                    if i < leaves.count && leaves[i].weight <= w {
                        merged.append(leaves[i]); i += 1
                    } else {
                        merged.append(Node(weight: w, symbol: -1)); j += 1
                    }
                } else {
                    merged.append(leaves[i]); i += 1
                }
            }
            levels.append(merged)
        }

        var take = 2 * (active.count - 1)
        for level in levels.reversed() {
            var packages = 0
            for node in level.prefix(take) {
                if node.symbol >= 0 {
                    lengths[node.symbol] += 1
                } else {
                    packages += 1
                }
            }
            take = 2 * packages
            if take == 0 { break }
        }
        return lengths
    }

    /// Generate canonical codes (RFC 1951 § 3.2.2) from a code-length
    /// array. Output is parallel to the input — entry `[i]` is the
    /// MSB-first code for symbol `i`, or 0 if `lengths[i] == 0`.
    static func canonicalCodes(lengths: [Int]) -> [UInt32] {
        var codes = [UInt32](repeating: 0, count: lengths.count)
        guard let maxLen = lengths.max(), maxLen > 0 else { return codes }
        var blCount = [Int](repeating: 0, count: maxLen + 1)
        for l in lengths { blCount[l] += 1 }
        var nextCode = [UInt32](repeating: 0, count: maxLen + 1)
        var code: UInt32 = 0
        blCount[0] = 0
        for bits in 1...maxLen {
            code = (code + UInt32(blCount[bits - 1])) << 1
            nextCode[bits] = code
        }
        for n in 0..<lengths.count {
            let len = lengths[n]
            if len != 0 {
                codes[n] = nextCode[len]
                nextCode[len] += 1
            }
        }
        return codes
    }
}
