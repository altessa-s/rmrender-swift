// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Darwin
import Foundation

/// Where a renderer gets the bytes of a document's files.
///
/// A document renderer never holds a network client or a blob cache and
/// fetches for itself: that would tie drawing to the protocol and to the
/// local index — two layers a package about ink has no business knowing, and
/// the one thing that would keep this package from standing on its own. What
/// is left is the only question a renderer actually asks: *give me the bytes
/// of this file*. Where they come from — the network, a cache, a folder of
/// fixtures — belongs to whoever calls.
public protocol PageBlobs: Sendable {
    /// A small file of the document: a page, `.content`, an attachment.
    ///
    /// - Parameters:
    ///   - hash: the blob's SHA-256, which is its address in the storage.
    ///   - name: the name the bytes are asked for under.
    ///   - owner: the document the bytes belong to, when the caller keeps a
    ///     cache that has to know whose they are; `nil` when nothing is kept.
    func data(hash: String, name: String, owner: String?) async throws -> Data

    /// The same, as a file on disk.
    ///
    /// A reader's PDF runs to hundreds of megabytes and the render may run in
    /// a process that is killed for memory, so the big ones are never held in
    /// one piece: `CGDataProvider(url:)` maps the file, and only the pages
    /// actually drawn are paged in.
    func file(
        hash: String,
        name: String,
        owner: String?,
        size: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> BlobFile
}

extension PageBlobs {
    /// Missing metadata permits index order. A fetch cancelled by the caller still ends a render.
    func content(in index: DocumentFiles, owner: String?) async throws -> Data? {
        guard let entry = index.file(withExtension: "content") else { return nil }

        do {
            return try await data(hash: entry.hash, name: entry.name, owner: owner)
        } catch let error where !RenderWork.isCancellation(error) {
            return nil
        }
    }
}

/// A file handed to a renderer, and who has to clean it up.
public struct BlobFile: Sendable {
    /// The file.
    public let url: URL
    /// `true` when the file is a temporary made for this call: a cached file
    /// belongs to the cache and must outlive the render.
    public let isTemporary: Bool

    /// Creates a handle on `url`, marked temporary where the renderer is to remove it.
    public init(url: URL, isTemporary: Bool) {
        self.url = url
        self.isTemporary = isTemporary
    }

    /// Removes the file when it is a temporary.
    func removeIfTemporary() {
        guard isTemporary, url.isFileURL else { return }

        // Unlink only the provider's file or link. A directory may contain unrelated files.
        url.withUnsafeFileSystemRepresentation { path in

            guard let path else {
                RMRenderLog.pageError("annotated: the temporary original has no filesystem path")
                return
            }

            guard unlink(path) != 0 else { return }

            let failure = errno

            if failure != ENOENT {
                RMRenderLog.pageError("annotated: could not remove the temporary original (errno \(failure))")
            }
        }
    }
}
