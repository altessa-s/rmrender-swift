// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation
import zlib

/// A zlib stream made a piece at a time, the way `/FlateDecode` wants it:
/// the two header bytes, the deflate blocks, the Adler-32 of the input —
/// what `PDFWriter.flate` makes in one go, from the same zlib at the same
/// level.
///
/// For operators written as they come (`InkStream`): a page written full is
/// megabytes of them, and pages are written side by side, so holding each
/// page's whole text until it was deflated was most of what a render held.
/// Here the text is handed over as it grows and only its deflated form is
/// kept.
///
/// Not `Sendable`: one writer feeds one stream.
final class StreamingFlate {
    /// The zlib stream.
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    /// Whether the encoder was set up, so that it is torn down.
    private let initialized: Bool
    /// Set up, and not failed since.
    private var ready: Bool
    /// What has been made, in pieces of about `pieceSize`: one growing
    /// buffer a page left a trail of freed blocks of every size behind it,
    /// and with a page on every core those stayed with the process.
    private var pieces: [Data] = []
    /// The piece being filled.
    private var piece = Data()
    /// The size at which a piece is closed.
    private static let pieceSize = 1 << 16
    /// The most input handed to zlib in one call: its counts are 32 bits.
    private static let inputLimit = 1 << 30
    /// The scratch buffer the encoder writes into.
    private var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    /// Whether the stream has been closed.
    private var finished = false

    /// Creates an encoder with its stream set up.
    init() {
        stream.initialize(to: z_stream())
        initialized =
            deflateInit_(stream, PDFWriter.flateLevel, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK
        ready = initialized
    }

    deinit {
        if initialized { deflateEnd(stream) }

        stream.deinitialize(count: 1)
        stream.deallocate()
    }

    /// `bytes` added to the stream.
    func append(_ bytes: UnsafeRawBufferPointer) {
        guard ready, !finished, !bytes.isEmpty, let base = bytes.baseAddress?.assumingMemoryBound(to: Bytef.self) else {
            return
        }

        var offset = 0

        while ready, offset < bytes.count {
            let count = min(Self.inputLimit, bytes.count - offset)
            stream.pointee.next_in = UnsafeMutablePointer(mutating: base + offset)
            stream.pointee.avail_in = uInt(count)
            run(finalizing: false)
            offset += count
        }
    }

    /// The finished stream in pieces, or `nil` where the encoder failed.
    /// Nothing may be appended after it.
    func finish() -> [Data]? {
        guard ready, !finished else { return nil }

        finished = true
        stream.pointee.next_in = nil
        stream.pointee.avail_in = 0
        run(finalizing: true)

        guard ready else { return nil }

        return pieces + [piece]
    }

    /// `data` deflated in one go, in pieces; `nil` where the encoder failed.
    static func deflate(_ data: Data) -> [Data]? {
        let flate = StreamingFlate()
        data.withUnsafeBytes { flate.append($0) }
        return flate.finish()
    }

    /// The input handed in so far deflated into `pieces`, and the stream
    /// ended when `finalizing`; failure leaves the stream not `ready`.
    private func run(finalizing: Bool) {
        let flush = finalizing ? Z_FINISH : Z_NO_FLUSH
        buffer.withUnsafeMutableBufferPointer { out in

            guard let destination = out.baseAddress else {
                ready = false
                return
            }

            while true {
                stream.pointee.next_out = destination
                stream.pointee.avail_out = uInt(out.count)
                let status = zlib.deflate(stream, flush)
                let produced = out.count - Int(stream.pointee.avail_out)

                if produced > 0 {
                    if piece.count + produced > Self.pieceSize, !piece.isEmpty {
                        pieces.append(piece)
                        piece = Data(capacity: Self.pieceSize)
                    }

                    piece.append(destination, count: produced)
                }

                if finalizing, status == Z_STREAM_END { return }

                // `Z_BUF_ERROR` is zlib saying it could make no progress: with
                // no flush asked for, everything handed in has been taken;
                // while finishing, it is a stream that will not end.
                if !finalizing, status == Z_BUF_ERROR { return }

                guard status == Z_OK else {
                    ready = false
                    return
                }

                if !finalizing, stream.pointee.avail_out > 0 { return }
            }
        }
    }
}
