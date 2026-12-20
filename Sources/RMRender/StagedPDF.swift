// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Darwin
import Foundation

/// A private sibling directory keeps partial output on the destination volume for atomic replacement.
final class StagedPDF: Sendable {
    /// The private directory the output is staged in.
    private let directory: URL
    /// The file to write the PDF to.
    let url: URL

    /// Creates a staging directory beside `destination`.
    init(for destination: URL) throws {
        directory = destination.deletingLastPathComponent().appending(path: ".rmrender-\(UUID().uuidString)")
        url = directory.appending(path: "export.pdf")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Moves the staged file to `destination`, replacing a regular file there.
    func install(at destination: URL) throws {
        var existing = stat()

        if lstat(destination.path, &existing) == 0, existing.st_mode & S_IFMT == S_IFREG {
            // Foundation carries permissions and other document metadata across a safe save.
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: url)
            return
        }

        guard rename(url.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
