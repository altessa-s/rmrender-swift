// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Darwin
import Foundation

/// A file the package writes under a name of its own and either moves into
/// place (`commit`) or throws away (`discard`).
///
/// Every path that lets such a file go goes through `discard`, so that a
/// failure halfway through a write leaves nothing behind on the volume and
/// the clean-up is written once rather than at each `throw`.
struct ScratchOutput: Sendable {
    /// Where the file is while it is being written.
    let url: URL

    /// Closes `handle`, if one is given, and removes the file. Both are
    /// best effort: the file is being abandoned, and a failure to close or
    /// remove it must not hide the error that made the caller abandon it.
    func discard(closing handle: FileHandle? = nil) {
        try? handle?.close()
        try? FileManager.default.removeItem(at: url)
    }

    /// Moves the file to `destination`, replacing what is there atomically
    /// on its volume (POSIX `rename`). On failure the error thrown carries
    /// the `errno` that `rename` set, and the file is left where it is: the
    /// caller's own clean-up discards it, so that there is one clean-up and
    /// not two.
    func commit(to destination: URL) throws {
        guard rename(url.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
