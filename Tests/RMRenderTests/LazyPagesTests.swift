// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import CoreGraphics
import CryptoKit
import Foundation
import RMLines
import Testing

@testable import RMRender

// A PDF export measures every page first and keeps nothing of it parsed, then
// parses each page again when it is drawn and lets it go. What these guard is
// that the drawing holds no more than a window of parsed pages, that each
// page is fetched once — measured, then drawn out of the bytes the measuring
// kept (`PageSpool`) — and that what comes out is what drawing every page
// parsed up front made.

// MARK: - Fixtures

/// Every fetch, by blob name, and how far the drawing had got when it came.
private final class Fetches: @unchecked Sendable {
    /// Guards the counts.
    private let lock = NSLock()
    /// The fetches so far, by blob name.
    private var counts: [String: Int] = [:]
    /// The number of pages the drawing has finished.
    private var drawn = 0
    /// For each page fetched a second time — to be drawn — how many pages
    /// ahead of the drawing it was.
    private var leads: [Int] = []

    /// Counts a fetch of `name`, and notes how far ahead of the drawing a page fetched for the second time is.
    func fetched(_ name: String) {
        lock.withLock {
            counts[name, default: 0] += 1

            // Pages are `doc/p<n>.rm`, counted from nought.
            guard counts[name] == 2, let page = Int(name.dropFirst("doc/p".count).dropLast(".rm".count)) else { return }

            leads.append(page - drawn)
        }
    }

    /// Records that the drawing has finished `pages` pages.
    func drew(_ pages: Int) {
        lock.withLock { drawn = pages }
    }

    /// The fetches of `name` so far.
    func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
    /// The greatest lead of a second fetch over the drawing.
    var furthestLead: Int { lock.withLock { leads.max() ?? 0 } }
    /// The number of pages fetched a second time.
    var secondFetches: Int { lock.withLock { leads.count } }
}

/// A blob source that counts what it is asked for.
private struct CountingBlobs: PageBlobs {
    /// The bytes of every blob, by hash.
    let blobs: [String: Data]
    /// Where the fetches are counted.
    let fetches: Fetches

    /// Counts the fetch and returns the bytes of `hash`.
    func data(hash: String, name: String, owner: String?) async throws -> Data {
        fetches.fetched(name)

        guard let bytes = blobs[hash] else { throw RenderError.malformedPage(name) }

        return bytes
    }

    /// Counts the fetch and writes the bytes of `hash` to a temporary file.
    func file(
        hash: String,
        name: String,
        owner: String?,
        size: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> BlobFile {
        guard let bytes = blobs[hash] else { throw RenderError.malformedPage(name) }

        let url = FileManager.default.temporaryDirectory.appending(path: "rmrender-lazy-\(UUID().uuidString).blob")
        try bytes.write(to: url)
        return BlobFile(url: url, isTemporary: true)
    }
}

/// Builds an index of `files` and the store of their bytes by hash.
private func document(_ files: [(name: String, bytes: Data)]) -> (index: DocumentFiles, blobs: [String: Data]) {
    var store: [String: Data] = [:]
    let entries = files.map { file in
        let hash = SHA256.hash(data: file.bytes).map { String(format: "%02x", $0) }.joined()
        store[hash] = file.bytes
        return DocumentFile(hash: hash, name: file.name, size: Int64(file.bytes.count))
    }
    return (DocumentFiles(files: entries), store)
}

/// A page with a stroke of its own, so no two pages share bytes.
private func inkedPage(_ seed: Int) -> Data {
    makePage(
        points: (0...12).map {
            StrokeSample(x: Float(-500 + $0 * 70 + seed), y: Float(200 + seed * 11 + $0 * 9), width: 20)
        })
}

/// A `.content` of pages `ids`, with a redirection to the original where `redirs` is set.
private func cPages(_ ids: [String], redirs: Bool = false, template: String? = nil) -> Data {
    let records = ids.enumerated().map { position, id in
        var fields = [#""id": "\#(id)""#]

        if redirs { fields.append(#""redir": {"timestamp": "1:2", "value": \#(position)}"#) }

        if let template { fields.append(#""template": {"timestamp": "1:2", "value": "\#(template)"}"#) }

        return "{\(fields.joined(separator: ", "))}"
    }
    return Data(#"{"formatVersion": 2, "cPages": {"pages": [\#(records.joined(separator: ", "))]}}"#.utf8)
}

/// A PDF of `pages` small pages.
private func originalPDF(pages: Int) throws -> Data {
    let data = NSMutableData()
    let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
    var box = CGRect(x: 0, y: 0, width: 300, height: 400)
    let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))

    for _ in 0..<pages {
        context.beginPDFPage(nil)
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 20, y: 20, width: 30, height: 30))
        context.endPDFPage()
    }

    context.closePDF()
    return data as Data
}

/// Every page of a PDF as pixels, drawn by CoreGraphics at its own size.
private func pixels(_ pdf: Data) throws -> [[UInt8]] {
    let document = try #require(CGDataProvider(data: pdf as CFData).flatMap(CGPDFDocument.init))
    return try (1...max(document.numberOfPages, 1)).map { number in
        let page = try #require(document.page(at: number))
        let box = page.getBoxRect(.mediaBox)
        let width = Int(box.width.rounded())
        let height = Int(box.height.rounded())
        let context = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: -box.minX, y: -box.minY)
        context.drawPDFPage(page)
        let buffer = try #require(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
        return Array(UnsafeBufferPointer(start: buffer, count: width * height * 4))
    }
}

// MARK: - The window

/// Runs 60 jobs with a limit of 4, some slower than others, and expects the results consumed in
/// order once each and no more than four answers waiting at any time.
@Test("A window of answers: in order, each consumed once, never more than the window held at once")
func boundedForEachHoldsAWindow() async throws {
    let jobs = Array(0..<60)
    let live = LiveCount()
    let order = FinishOrder()
    var consumed: [Int] = []
    try await RenderWork.boundedConcurrentForEach(jobs, limit: 4) { job in
        // Out of order on purpose: an early job that finishes last must not
        // let the ones behind it pile up. Every fifth job waits for the one
        // after it, which the window of four always has in flight with it.
        if job.isMultiple(of: 5), job + 1 < jobs.count { await order.waitFor(job + 1) }

        live.produced()
        await order.finish(job)
        return job * 10
    } consume: { position, value in
        #expect(value == jobs[position] * 10)
        consumed.append(position)
        live.consumed()
    }
    #expect(consumed == jobs)
    #expect(live.most <= 4)
}

/// Throws from job 7 of 20, and then from the consumer, and expects the error to come out and no
/// value after the failure to be consumed.
@Test("A window ends at the first failure, of a job or of the consumer")
func boundedForEachStopsAtAFailure() async throws {
    struct Stop: Error {}
    var seen: [Int] = []
    await #expect(throws: Stop.self) {
        try await RenderWork.boundedConcurrentForEach(Array(0..<20), limit: 3) { job in

            if job == 7 { throw Stop() }

            return job
        } consume: { _, value in
            seen.append(value)
        }
    }
    // In order and none past the failure; how many came before it is the
    // scheduler's to say.
    #expect(seen == Array(0..<seen.count) && seen.count <= 7)
    await #expect(throws: Stop.self) {
        try await RenderWork.boundedConcurrentForEach(Array(0..<20), limit: 3) {
            $0
        } consume: { _, value in

            if value == 2 { throw Stop() }
        }
    }
}

/// Answers made and not yet consumed, and the most there ever were.
private final class LiveCount: @unchecked Sendable {
    /// Guards the counts.
    private let lock = NSLock()
    /// The answers made and not yet consumed.
    private var waiting = 0
    /// The most there have been at once.
    private var highest = 0

    /// Counts an answer made.
    func produced() {
        lock.withLock {
            waiting += 1
            highest = max(highest, waiting)
        }
    }

    /// Counts an answer consumed.
    func consumed() { lock.withLock { waiting -= 1 } }
    /// The most answers waiting at once.
    var most: Int { lock.withLock { highest } }
}

// MARK: - Notebooks

/// The files of a notebook of `pages` pages.
private func notebook(pages: Int) -> [(name: String, bytes: Data)] {
    // Page 3 is torn and page 5 was never written on: both are sheets the
    // walk makes itself, and neither may be fetched to be drawn.
    var ids: [String] = []
    var files: [(name: String, bytes: Data)] = []

    for page in 0..<pages {
        ids.append("p\(page)")

        if page == 5 { continue }

        files.append(("doc/p\(page).rm", page == 3 ? Data("not a page".utf8) : inkedPage(page)))
    }

    return files + [("doc.content", cPages(ids, template: "Isometric"))]
}

/// Renders 30 pages with page 5 unwritten and expects each written page fetched once (twice is
/// measuring and drawing), page 5 never, and the output the same as an eager render.
@Test("A notebook's PDF fetches each written page once — measured, then drawn — and draws what the parse holds")
func notebookPagesAreParsedWhenDrawn() async throws {
    let (index, store) = document(notebook(pages: 30))
    let fetches = Fetches()
    let renderer = NotebookRenderer(blobs: CountingBlobs(blobs: store, fetches: fetches))
    let lazy = try await renderer.renderPDF(documentID: "doc", index: index)

    for page in 0..<30 where page != 5 {
        #expect(fetches.count("doc/p\(page).rm") == 1, "page \(page)")
    }
    #expect(fetches.count("doc/p5.rm") == 0)

    // What drawing every page parsed up front makes, as the export did.
    let parsed = try await NotebookRenderer(blobs: CountingBlobs(blobs: store, fetches: Fetches()))
        .parsed(documentID: "doc", index: index)
    let eager = try PageRenderer.pdf(pages: parsed.pages, pageSize: parsed.pageSize, assets: parsed.assets)
    #expect(try pixels(lazy) == pixels(eager))

    // And the file route draws the same pages.
    let output = FileManager.default.temporaryDirectory.appending(path: "rmrender-lazy-\(UUID().uuidString).pdf")

    defer { try? FileManager.default.removeItem(at: output) }

    try await renderer.renderPDF(documentID: "doc", index: index, to: output)
    #expect(try pixels(Data(contentsOf: output)) == pixels(eager))
}

/// Renders a `.content` that lists no page and expects the pixels of one blank sheet.
@Test("A notebook with no page at all is still one blank sheet when drawn lazily")
func emptyNotebookStillDrawsASheet() async throws {
    let (index, store) = document([("doc.content", cPages([]))])
    let pdf = try await NotebookRenderer(blobs: CountingBlobs(blobs: store, fetches: Fetches()))
        .renderPDF(documentID: "doc", index: index)
    #expect(try pixels(pdf) == pixels(try PageRenderer.pdf(pages: [])))
}

// MARK: - Annotated documents

/// The files of an annotated document of `pages` pages.
private func annotatedDocument(pages: Int) throws -> [(name: String, bytes: Data)] {
    let ids = (0..<pages).map { "p\($0)" }
    // Page 2 carries no marks at all, and nothing of it is fetched to draw.
    return [("doc.pdf", try originalPDF(pages: pages)), ("doc.content", cPages(ids, redirs: true))]
        + (0..<pages).filter { $0 != 2 }.map { ("doc/p\($0).rm", inkedPage($0)) }
}

/// Seen through the fetches, so without a spool: the drawing then fetches each
/// page as it parses it, and how far ahead that is is the window.
@Test("A redraw parses a page's marks when it comes to the page, never further ahead than the window")
func redrawHoldsAWindowOfMarks() async throws {
    let pages = 40
    let (index, store) = document(try annotatedDocument(pages: pages))
    let fetches = Fetches()
    let originalBytes = Int64(try #require(index.file(withExtension: "pdf")).size)
    let output = FileManager.default.temporaryDirectory.appending(path: "rmrender-lazy-\(UUID().uuidString).pdf")

    defer { try? FileManager.default.removeItem(at: output) }

    try await AnnotatedPDFRenderer(
        blobs: CountingBlobs(blobs: store, fetches: fetches), nativeRunPages: AnnotatedPDFRenderer.nativeRunPages,
        spooling: nil
    ).renderPDF(
        documentID: "doc", index: index, to: output, allowOverlay: false,
        onProgress: { completed, _ in

            if completed > originalBytes { fetches.drew(Int(completed - originalBytes)) }
        }
    )
    #expect(fetches.secondFetches == pages - 1)
    #expect(fetches.furthestLead <= RenderWork.inkConcurrency)
    #expect(fetches.count("doc/p2.rm") == 0)
    #expect(try #require(CGPDFDocument(output as CFURL)).numberOfPages == pages)
}

/// Overlays and redraws twelve marked pages and expects each page fetched once for the overlay and
/// the redraw drawing the same marks.
@Test("The overlay fetches each marked page once and draws the redraw's marks")
func overlayParsesMarksWhenWritten() async throws {
    let pages = 12
    let files = try annotatedDocument(pages: pages)
    let (index, store) = document(files)
    let fetches = Fetches()
    let renderer = AnnotatedPDFRenderer(blobs: CountingBlobs(blobs: store, fetches: fetches))
    let overlaid = FileManager.default.temporaryDirectory.appending(path: "rmrender-lazy-\(UUID().uuidString).pdf")
    let redrawn = FileManager.default.temporaryDirectory.appending(path: "rmrender-lazy-\(UUID().uuidString).pdf")

    defer {
        try? FileManager.default.removeItem(at: overlaid)
        try? FileManager.default.removeItem(at: redrawn)
    }

    try await renderer.renderPDF(documentID: "doc", index: index, to: overlaid)

    for page in 0..<pages where page != 2 {
        #expect(fetches.count("doc/p\(page).rm") == 1, "page \(page)")
    }

    // The overlay is an incremental update of the original: it has to be one.
    let original = try #require(files.first { $0.name == "doc.pdf" }).bytes
    let written = try Data(contentsOf: overlaid)
    #expect(written.prefix(original.count) == original)

    try await renderer.renderPDF(documentID: "doc", index: index, to: redrawn, allowOverlay: false)
    #expect(try pixels(written).count == pages)
    #expect(try pixels(Data(contentsOf: redrawn)).count == pages)
}
