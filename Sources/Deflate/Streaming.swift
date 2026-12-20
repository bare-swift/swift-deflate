// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Copyright (c) 2026 The bare-swift Project Authors.

import Bytes

extension Deflate.Streaming {
    /// Streaming DEFLATE encoder. Feed chunks via ``update(_:)`` and
    /// terminate with ``finish()``. The encoder emits one DEFLATE block
    /// per ``update(_:)`` call (dynamic-Huffman for non-`.none` levels;
    /// stored blocks for `.none`). By default each block is independent: no
    /// match reaches into an earlier chunk. Since v0.8 (RFC-0053),
    /// ``init(level:windowBits:matchAcrossChunks:)`` lets matches reach back
    /// into earlier chunks, up to `2^windowBits` bytes.
    ///
    /// Usage:
    /// ```swift
    /// var encoder = Deflate.Streaming.Encoder(level: .default)
    /// encoder.update(chunk1)
    /// encoder.update(chunk2)
    /// let compressed = try encoder.finish()
    /// let plain = try Deflate.inflate(compressed)
    /// // plain == chunk1 + chunk2
    /// ```
    ///
    /// `Encoder` is a value type. Copying mid-stream produces two
    /// divergent encoders. Treat as single-owner.
    ///
    /// After ``finish()`` the encoder is in the finished state.
    /// ``update(_:)`` after finish is a silent no-op; double-finish throws
    /// ``DeflateError/encoderFinished``.
    ///
    /// Streaming `.fast` / `.default` / `.best` all emit dynamic-Huffman
    /// blocks. The 3-candidate pick-smallest from
    /// ``Deflate/encode(_:level:)`` one-shot does not apply in streaming
    /// (requires future visibility).
    public struct Encoder: Sendable {
        private enum State: Sendable {
            case open
            case finished
        }

        public let level: Deflate.Encoder.Level

        /// The base-2 logarithm of the farthest a match reaches back, 8 through 15.
        public let windowBits: Int

        /// Whether matches may reach into earlier ``update(_:)`` chunks.
        public let matchAcrossChunks: Bool

        private var writer: BitWriter
        private var state: State
        private var matcher: WindowMatcher

        public init(level: Deflate.Encoder.Level = .default) {
            self.init(level: level, windowBits: 15)
        }

        /// An encoder whose matches reach back at most `2^windowBits` bytes.
        ///
        /// permessage-deflate (RFC 7692) lets a peer limit the window to 8–15 bits. Unlike
        /// zlib, which cannot compress with 8 and uses 9, this encoder honours 8. Values are
        /// clamped to 8...15.
        public init(level: Deflate.Encoder.Level = .default, windowBits: Int) {
            self.init(level: level, windowBits: windowBits, matchAcrossChunks: false)
        }

        /// An encoder that, with `matchAcrossChunks`, lets matches reach back into earlier
        /// ``update(_:)`` chunks, up to `2^windowBits` bytes, as zlib does.
        ///
        /// Without it, each chunk is compressed on its own, as before v0.8. With it, a
        /// stream of small chunks, such as WebSocket messages under permessage-deflate's
        /// context takeover, compresses far better. Call ``reset()`` to stop matches from
        /// reaching before a point. Added in v0.8 (RFC-0053).
        public init(level: Deflate.Encoder.Level = .default, windowBits: Int = 15, matchAcrossChunks: Bool) {
            self.level = level
            self.windowBits = Swift.max(8, Swift.min(15, windowBits))
            self.matchAcrossChunks = matchAcrossChunks
            self.writer = BitWriter()
            self.state = .open
            self.matcher = WindowMatcher(
                maxChain: Self.maxChain(level), window: 1 << self.windowBits, acrossChunks: matchAcrossChunks)
        }

        private static func maxChain(_ level: Deflate.Encoder.Level) -> Int {
            switch level {
            case .none: return 0  // unused: `.none` emits stored blocks.
            case .fast: return 8
            case .default: return 32
            case .best: return 4096
            }
        }

        /// Feed a chunk to the encoder. Emits one DEFLATE block per call
        /// (or N stored blocks if `level == .none` and `chunk.count > 65 535`).
        /// Empty chunk = no-op. Silent no-op when called after ``finish()``.
        public mutating func update(_ chunk: Bytes) {
            guard case .open = state else { return }
            if chunk.isEmpty { return }

            switch level {
            case .none:
                emitStoredBlocks(chunk: chunk, isFinal: false)
            case .fast, .default, .best:
                emitDynamicBlock(chunk: chunk, isFinal: false)
            }
        }

        /// Return the byte-aligned portion of the accumulated stream so far,
        /// resetting the internal byte buffer. The encoder remains in the
        /// open state — subsequent ``update(_:)`` and ``finish()`` calls
        /// produce the remainder of the stream.
        ///
        /// Concatenating all `drain()` returns with the final `finish()`
        /// return produces the **same bytes** as a single `finish()` call
        /// would have produced (byte-for-byte equality, per RFC 1951).
        ///
        /// Does NOT byte-align (the partial-byte buffer survives drain) and
        /// does NOT emit a terminator block (that is `finish()`'s job).
        /// Silent no-op (returns empty `Bytes`) when called after `finish()`.
        ///
        /// Added in v0.4 for multi-coding HTTP streaming composition via
        /// swift-content-encoding v0.6.
        public mutating func drain() -> Bytes {
            guard case .open = state else { return Bytes() }
            return writer.drain()
        }

        /// Returns everything compressed so far, byte-aligned, and leaves the stream open: a
        /// sync flush (zlib's `Z_SYNC_FLUSH`).
        ///
        /// The output ends with an empty stored block that is not final, so its last four
        /// bytes are `00 00 FF FF`. A decoder that has read it has decoded every byte passed
        /// to ``update(_:)`` so far. permessage-deflate (RFC 7692 § 7.2.1) sends each
        /// message this way and strips the four bytes. Silent no-op (returns empty `Bytes`)
        /// after ``finish()``.
        public mutating func syncFlush() -> Bytes {
            guard case .open = state else { return Bytes() }
            //   BFINAL=0, BTYPE=00, align, LEN=0x0000, NLEN=0xFFFF.
            writer.writeBits(0, count: 1)
            writer.writeBits(0, count: 2)
            writer.alignToByte()
            writer.writeByte(0x00); writer.writeByte(0x00)
            writer.writeByte(0xFF); writer.writeByte(0xFF)
            return writer.drain()
        }

        /// Forgets the input so far: later matches cannot refer to anything before this
        /// point. The stream stays open and nothing is written. Without
        /// ``matchAcrossChunks`` this changes nothing, since no match crosses a chunk.
        ///
        /// permessage-deflate's `no_context_takeover` (RFC 7692 § 7.1.1) calls this after
        /// each message's ``syncFlush()``, so every message decodes on its own. Added in
        /// v0.8 (RFC-0053).
        public mutating func reset() {
            matcher.reset()
        }

        /// Emit a 5-byte empty stored block terminator (RFC 1951 § 3.2.4)
        /// and return the accumulated bytes. Throws
        /// ``DeflateError/encoderFinished`` on double-call.
        public mutating func finish() throws(DeflateError) -> Bytes {
            guard case .open = state else { throw .encoderFinished }
            state = .finished

            // Terminator: empty stored block with BFINAL=1.
            //   BFINAL=1, BTYPE=00, align, LEN=0x0000, NLEN=0xFFFF.
            writer.writeBits(1, count: 1)
            writer.writeBits(0, count: 2)
            writer.alignToByte()
            writer.writeByte(0x00); writer.writeByte(0x00)
            writer.writeByte(0xFF); writer.writeByte(0xFF)

            return writer.finish()
        }

        // MARK: - Internal block emit

        private mutating func emitDynamicBlock(chunk: Bytes, isFinal: Bool) {
            let tokens = collectTokens(chunk: chunk)
            BlockEncoder.emitDynamic(tokens: tokens, isFinal: isFinal, allowFixed: true, writer: &writer)
        }

        private mutating func emitStoredBlocks(chunk: Bytes, isFinal: Bool) {
            let total = chunk.storage.count
            var pos = 0
            while pos < total {
                let blockSize = Swift.min(Deflater.storedBlockMax, total - pos)
                let isLastOfChunk = (pos + blockSize) == total
                let blockIsFinal = isFinal && isLastOfChunk

                writer.writeBits(blockIsFinal ? 1 : 0, count: 1)
                writer.writeBits(0, count: 2)
                writer.alignToByte()
                let len = UInt16(blockSize)
                let nlen = ~len
                writer.writeByte(UInt8(truncatingIfNeeded: len & 0xFF))
                writer.writeByte(UInt8(truncatingIfNeeded: (len >> 8) & 0xFF))
                writer.writeByte(UInt8(truncatingIfNeeded: nlen & 0xFF))
                writer.writeByte(UInt8(truncatingIfNeeded: (nlen >> 8) & 0xFF))
                for i in 0..<blockSize {
                    writer.writeByte(chunk.storage[pos + i])
                }
                pos += blockSize
            }
        }

        /// LZ77 over the chunk. The matcher keeps the last `2^windowBits` bytes of earlier
        /// chunks, so matches may reach back into them (v0.8, RFC-0053).
        private mutating func collectTokens(chunk: Bytes) -> [Token] {
            matcher.append(chunk.storage)
            var tokens: [Token] = []
            tokens.reserveCapacity(chunk.storage.count / 4)
            let end = matcher.end
            var pos = end - chunk.storage.count
            while pos < end {
                let (matchLen, matchDist) = matcher.findMatch(at: pos)
                if matchLen >= WindowMatcher.minMatch {
                    tokens.append(.match(length: matchLen, distance: matchDist))
                    for k in 1..<matchLen {
                        matcher.insert(at: pos + k)
                    }
                    pos += matchLen
                } else {
                    tokens.append(.literal(matcher.buffer[pos - matcher.base]))
                    pos += 1
                }
            }
            return tokens
        }
    }
}

extension Deflate.Streaming {
    /// Streaming DEFLATE decoder. Feed compressed chunks via ``update(_:)``
    /// and finalize with ``finish()``. The decoder mirrors
    /// ``Deflate/Streaming/Encoder``'s shape for API symmetry.
    ///
    /// Usage:
    /// ```swift
    /// var decoder = Deflate.Streaming.Decoder()
    /// decoder.update(compressedChunk1)
    /// decoder.update(compressedChunk2)
    /// let decompressed = try decoder.finish()
    /// // decompressed == Deflate.inflate(compressedChunk1 + compressedChunk2)
    /// ```
    ///
    /// **v0.6 implementation note:** the decoder runs a state-machine
    /// `StreamingInflater` internally, yielding decoded bytes incrementally
    /// per `update(_:)` call. The reader is checkpointed before each
    /// symbol read; truncated input rewinds to the checkpoint so the
    /// next `update(_:)` resumes cleanly. v0.5's buffering-wrap path is
    /// removed; the public API surface (init/update/finish) is unchanged.
    ///
    /// `Decoder` is a value type. Copying mid-stream produces two divergent
    /// decoders. Treat as single-owner.
    ///
    /// After ``finish()`` the decoder is in the finished state.
    /// ``update(_:)`` after finish is a silent no-op; double-finish throws
    /// ``DeflateError/decoderFinished``.
    ///
    /// Added in v0.5 per RFC-0035; refactored to true memory-streaming in
    /// v0.6 per RFC-0039.
    public struct Decoder: Sendable {
        private enum State: Sendable {
            case open
            case finished
        }

        private var inflater: StreamingInflater
        private var pendingError: DeflateError?
        private var state: State

        public init() {
            self.inflater = StreamingInflater()
            self.pendingError = nil
            self.state = .open
        }

        /// A decoder that stops with ``DeflateError/outputTooLarge`` once more than
        /// `maxOutput` decoded bytes are waiting for ``drain()`` or ``finish()``.
        ///
        /// Use it for input from a peer: a few kilobytes of DEFLATE can expand to gigabytes.
        /// The check runs while decoding, before the output is stored.
        public init(maxOutput: Int) {
            self.inflater = StreamingInflater(limit: Swift.max(0, maxOutput))
            self.pendingError = nil
            self.state = .open
        }

        /// Decodes the input fed so far and returns the output not returned before. The
        /// stream stays open, and the last 32 KiB of output stay as the window, so later
        /// input may refer back to it.
        ///
        /// permessage-deflate (RFC 7692) feeds each message plus `00 00 FF FF` and drains;
        /// with context takeover the next message refers back into earlier ones. Unlike
        /// ``update(_:)``, this throws a decode error as soon as there is one. Silent no-op
        /// (returns empty `Bytes`) after ``finish()``.
        public mutating func drain() throws(DeflateError) -> Bytes {
            guard case .open = state else { return Bytes() }
            if let pendingError { throw pendingError }
            do {
                try inflater.run()
            } catch {
                pendingError = error
                throw error
            }
            return Bytes(inflater.drain())
        }

        /// Bytes of output held, for tests: at most 32 KiB after ``drain()``.
        var inflaterOutputCount: Int { inflater.output.count }

        /// Starts a new stream: forgets the window, the input and any error, and keeps the
        /// output limit. Works after ``finish()`` too.
        public mutating func reset() {
            inflater = StreamingInflater(limit: inflater.limit)
            pendingError = nil
            state = .open
        }

        /// Feed a chunk of compressed input. The state-machine
        /// `StreamingInflater` consumes as much as buffered input allows
        /// and pauses cleanly at a symbol checkpoint when more input is
        /// needed. Empty chunk = no-op. Silent no-op when called after
        /// ``finish()``.
        ///
        /// Real `DeflateError` cases encountered during `update(_:)` are
        /// captured and surfaced at the next ``finish()`` call (the public
        /// API contract — same as v0.5: only ``finish()`` throws decode
        /// errors).
        public mutating func update(_ chunk: Bytes) {
            guard case .open = state else { return }
            if chunk.isEmpty { return }
            if pendingError != nil { return }
            inflater.feed(chunk.storage)
            do {
                try inflater.run()
            } catch {
                pendingError = error
            }
        }

        /// Finalize the stream. If a real decode error was captured during
        /// `update(_:)`, throws it now. Otherwise runs the state machine
        /// once more (in case the last `update(_:)` paused mid-symbol with
        /// the necessary trailing bytes already available), then requires
        /// the machine to have reached `.done`. Returns the accumulated
        /// decoded bytes.
        ///
        /// Throws ``DeflateError/decoderFinished`` on double-call. Throws
        /// other `DeflateError` cases (e.g. `.truncated`,
        /// `.invalidHuffmanTable`) if the buffered input is not a complete
        /// valid DEFLATE stream.
        public mutating func finish() throws(DeflateError) -> Bytes {
            guard case .open = state else { throw .decoderFinished }
            state = .finished
            if let err = pendingError {
                throw err
            }
            do {
                try inflater.run()
            } catch {
                throw error
            }
            switch inflater.phase {
            case .done:
                return Bytes(inflater.drain())
            default:
                // Stream paused expecting more input that never arrived.
                throw .truncated
            }
        }
    }
}
