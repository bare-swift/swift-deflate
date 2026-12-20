// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

/// LZ77 hash-chain match finder for the streaming encoder. It keeps its state across
/// chunks (RFC-0053 D1):
///
/// - `buffer` holds the last `window` bytes of earlier chunks followed by the current one.
/// - Positions are absolute stream offsets. `buffer[0]` is position `base`.
/// - The hash tables are allocated once. Entries store `position - origin + 1` as `UInt32`,
///   with 0 for empty, and are rebased before they could overflow.
///
/// A match never reaches back more than `window` bytes, never before `floor` (the last
/// ``reset()``), and never past the end of the current chunk.
struct WindowMatcher {
    static let minMatch = Matcher.minMatch
    static let maxMatch = Matcher.maxMatch
    static let hashBits = Matcher.hashBits
    static let hashSize = 1 << hashBits
    static let hashMask = hashSize - 1
    static let chainSize = Matcher.windowSize
    static let chainMask = chainSize - 1
    /// Rebase once relative positions pass this, well below `UInt32.max`. Tests lower it.
    let rebaseThreshold: Int

    let window: Int
    let maxChain: Int
    /// Whether matches may reach into earlier chunks. When false, every ``append(_:)``
    /// starts afresh, as the 0.7 encoder did, but without clearing the tables.
    let acrossChunks: Bool

    private(set) var buffer: ContiguousArray<UInt8> = []
    /// The absolute position of `buffer[0]`.
    private(set) var base = 0
    /// Matches may not start before this absolute position.
    private var floor = 0
    /// Table entries are relative to this absolute position.
    private var origin = 0
    private var head: [UInt32]
    private var prev: [UInt32]

    init(maxChain: Int, window: Int, acrossChunks: Bool = true, rebaseThreshold: Int = 1 << 30) {
        self.maxChain = maxChain
        self.acrossChunks = acrossChunks
        self.rebaseThreshold = rebaseThreshold
        self.window = Swift.min(window, Matcher.windowSize)
        self.head = [UInt32](repeating: 0, count: Self.hashSize)
        self.prev = [UInt32](repeating: 0, count: Self.chainSize)
    }

    /// The absolute position one past the last byte appended.
    var end: Int { base + buffer.count }

    /// Appends the next chunk, first dropping history older than the window.
    mutating func append(_ chunk: ContiguousArray<UInt8>) {
        if !acrossChunks {
            let start = end
            buffer.removeAll(keepingCapacity: true)
            base = start
            floor = start
        }
        let keep = Swift.min(buffer.count, window)
        // Drop in bulk: only once the history is at least twice what we keep, so the
        // copy is amortised over at least `window` bytes of input.
        if buffer.count - keep >= Swift.max(window, 4096) {
            let drop = buffer.count - keep
            buffer.removeFirst(drop)
            base += drop
        }
        let oldEnd = end
        buffer.append(contentsOf: chunk)
        if end - origin > rebaseThreshold { rebase() }
        // The last two positions of the previous chunk had no 3 bytes to hash. Now they
        // do, so record them for later matches.
        let start = Swift.max(base, oldEnd - (Self.minMatch - 1), floor)
        if start < oldEnd {
            for pos in start..<oldEnd { insert(at: pos) }
        }
    }

    /// Forgets the history: later matches cannot reach before the current end.
    mutating func reset() {
        floor = end
    }

    /// Returns the best match at absolute position `pos` and records `pos` in the chains.
    mutating func findMatch(at pos: Int) -> (length: Int, distance: Int) {
        guard pos + Self.minMatch <= end else { return (0, 0) }
        return buffer.withUnsafeBufferPointer { buf in
            let at = pos - base
            let h = Self.hash3(buf, at)
            let chainStart = Int(head[h])
            let entry = UInt32(truncatingIfNeeded: pos - origin + 1)
            head[h] = entry
            prev[pos & Self.chainMask] = UInt32(truncatingIfNeeded: chainStart)

            let minPos = Swift.max(floor, base, pos - window)
            let maxLen = Swift.min(Self.maxMatch, end - pos)
            var bestLen = 0
            var bestDist = 0
            var link = chainStart
            var chainLeft = maxChain
            while link != 0 && chainLeft > 0 {
                let candidate = link - 1 + origin
                if candidate < minPos || candidate >= pos { break }
                let c = candidate - base
                if bestLen >= Self.minMatch && buf[c + bestLen] != buf[at + bestLen] {
                    link = Int(prev[candidate & Self.chainMask])
                    chainLeft -= 1
                    continue
                }
                var k = 0
                while k < maxLen && buf[c + k] == buf[at + k] { k += 1 }
                if k >= Self.minMatch && k > bestLen {
                    bestLen = k
                    bestDist = pos - candidate
                    if k >= maxLen { break }
                }
                link = Int(prev[candidate & Self.chainMask])
                chainLeft -= 1
            }
            return (bestLen, bestDist)
        }
    }

    /// Records `pos` in the chains without searching.
    mutating func insert(at pos: Int) {
        guard pos + Self.minMatch <= end else { return }
        let h = buffer.withUnsafeBufferPointer { Self.hash3($0, pos - base) }
        prev[pos & Self.chainMask] = head[h]
        head[h] = UInt32(truncatingIfNeeded: pos - origin + 1)
    }

    private static func hash3(_ buf: UnsafeBufferPointer<UInt8>, _ at: Int) -> Int {
        let a = Int(buf[at]), b = Int(buf[at + 1]), c = Int(buf[at + 2])
        return ((a &<< 10) ^ (b &<< 5) ^ c) & hashMask
    }

    /// Moves `origin` up to the oldest position a match can still use. Entries older than
    /// that become empty.
    private mutating func rebase() {
        let newOrigin = Swift.max(origin, Swift.max(floor, base, end - window) - 1)
        let shift = UInt32(newOrigin - origin)
        guard shift > 0 else { return }
        for i in head.indices { head[i] = head[i] > shift ? head[i] - shift : 0 }
        for i in prev.indices { prev[i] = prev[i] > shift ? prev[i] - shift : 0 }
        origin = newOrigin
    }
}
