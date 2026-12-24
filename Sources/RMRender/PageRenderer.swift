// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import CoreGraphics
import CoreText
import Foundation
import RMLines
import RMMarks

/// Drawing parsed pages into a PDF.
///
/// Free functions with no actor isolation: a caller can run them from
/// `Task.detached`, so that rendering a large notebook does not occupy any
/// of its actors.
///
/// Frozen: this framework ships in lockstep with what links it, so there is
/// no ABI to protect — and an exhaustive `switch` over these cases in a
/// consumer is the point. A new case must break its build, not fall into an
/// `@unknown default`.
@frozen
public enum PageRenderer {
    /// The tablet's page size in points, one to one with its pixels. A
    /// document may declare its own (`customZoomPageWidth` and
    /// `customZoomPageHeight` in `.content`) — this value is for when it says
    /// nothing.
    public static let defaultPageSize = CGSize(width: 1404, height: 1872)

    /// The longest side a declared canvas may have, in `.rm` units.
    ///
    /// Not a measurement but a fence: every tablet's canvas is a couple of
    /// thousand units a side, and a declared size is read off a file —
    /// `customZoomPageWidth` in `.content`, the scene block of a page — that
    /// can say `1e300`. Taken at its word that is a bitmap nobody can
    /// allocate, a PDF box no reader opens, and an `Int(_:)` that traps.
    static let maximumCanvasSide: CGFloat = 100_000

    /// A declared canvas, or `nil` where it is not one a page could have:
    /// not finite, not positive, or past `maximumCanvasSide`. A size refused
    /// here is a size not declared, and the next one in line has its say.
    static func plausibleCanvas(_ size: CGSize?) -> CGSize? {
        guard let size,
            size.width.isFinite, size.height.isFinite,
            size.width > 0, size.height > 0,
            size.width <= maximumCanvasSide, size.height <= maximumCanvasSide
        else { return nil }

        return size
    }

    /// The most pixels one page's bitmap may have — a gigabyte in RGBA. Four
    /// times the pixel ceiling of an attachment, and the same kind of
    /// number: a Paper Pro page grown five sheets down and drawn at twice its
    /// size is about seventy megapixels, while ink written a million units
    /// below the page asks for billions, which is the process killed for
    /// memory rather than an error. Past it the page is refused with
    /// `RenderError.bitmapContextUnavailable`, as CoreGraphics would refuse
    /// a context it cannot make.
    static let maximumPagePixels = 256_000_000

    /// The renderer version: a number that changes whenever the same input
    /// would be drawn differently. A host that caches rendered pages can key
    /// its cache on it, so that output made under old drawing rules is
    /// replaced.
    ///
    /// Bump it together with any change to the drawing or to the numbers in
    /// `Calibration`. Never reuse a number.
    public static let version = 95

    /// The pages as a PDF held in memory.
    ///
    /// Convenient, and that is all it is for: the whole output stands in the
    /// process beside the parsed pages and their attachments. The product path
    /// writes to a file — see the overload below. This one is for tests and for
    /// command-line use, where the documents are small and a `Data` reads better.
    ///
    /// An image whose attachment is absent from `assets`, or whose bytes do
    /// not decode, leaves a hole where it stood and a line in the log; the
    /// page is drawn all the same. The same holds for the other entry points
    /// here.
    public static func pdf(
        pages: [RMPage],
        pageSize: CGSize = defaultPageSize,
        paper: PaperSize = .a4,
        // The bytes of the pages' attachments, by file name. They live in
        // the document's index as blobs of their own, so the caller fetches
        // and the renderer draws.
        assets: [String: Data] = [:],
        author: String? = nil
    ) throws -> Data {
        guard let buffer = CFDataCreateMutable(nil, 0) else {
            throw RenderError.pdfContextUnavailable
        }

        try pdf(
            pages: pages, pageSize: pageSize, paper: paper, assets: assets, author: author,
            into: PDFSink(data: buffer)
        )
        return buffer as Data
    }

    /// One page as a bitmap, for OCR and anything else that needs pixels
    /// rather than a PDF.
    ///
    /// The same stroke and template drawing as the PDF path, without a PDF
    /// intermediary: Vision asks for a `CGImage`, and round-tripping through
    /// a page of a PDF would spend memory and lose nothing worth keeping.
    /// `scale` multiplies the tablet canvas — 1 is one pixel per point.
    /// `inkOnly` draws the handwriting alone — no typed text, no highlight,
    /// no placed picture — for a recogniser that is to read the hand and
    /// nothing else: typed text is carried as text by whoever asks, and a
    /// page with both would give it twice. The text is still laid out, so
    /// the strokes anchored to it keep their places.
    public static func image(
        page: RMPage,
        pageSize: CGSize = defaultPageSize,
        scale: CGFloat = 1,
        assets: [String: Data] = [:],
        inkOnly: Bool = false,
        grayscale: Bool = false
    ) throws -> CGImage {
        try image(
            page: page, pageSize: pageSize, scale: scale, images: PageImages(bytes: assets), inkOnly: inkOnly,
            grayscale: grayscale
        )
    }

    /// The same, with the attachments already decoded where a caller has
    /// them so (`ParsedNotebook.images`).
    static func image(
        page: RMPage,
        pageSize: CGSize,
        scale: CGFloat,
        images: PageImages,
        inkOnly: Bool,
        grayscale: Bool
    ) throws -> CGImage {
        // Grown as a PDF page grows (`grownSheet`, shared with
        // `pdf(pages:pageSize:paper:...)` above), but never cut: a page
        // stretched with the tablet's "extend page" runs its ink past
        // `pageSize` on purpose, and a bitmap allocated at the plain
        // `pageSize` simply never has the pixels for what lies beyond it —
        // not blurred, not downscaled, absent, which is why no OCR engine
        // could ever have recognised it. An exported PDF trims ink that
        // hangs a little over an edge, and the PDF path follows it; a
        // bitmap is read by an engine or looked at as a picture, and a line
        // written just under the edge is a line lost to both.
        let geometry = page.text.map { TextGeometry($0, pageSize: pageSize) }
        let bounds = contentBounds(of: page, pageSize: pageSize, edge: .uncut, geometry: geometry)
        let sheet = grownSheet(from: bounds, floor: pageSize, scale: 1)
        let context = try whiteBitmap(sheet: sheet, scale: scale, grayscale: grayscale)
        context.saveGState()
        context.scaleBy(x: scale, y: scale)
        // The same placement the PDF page uses to put a grown page's ink on
        // its sheet: centred sideways, pressed to the top. `scale: 1` here —
        // the device-pixel density already went into `context.scaleBy`
        // above, and this transform only has to place `.rm` units on a sheet
        // stated in the same units.
        context.concatenate(placement(of: bounds, on: sheet, scale: 1))
        draw(
            page, in: context, pageSize: pageSize, bounds: bounds, images: images, inkOnly: inkOnly, geometry: geometry
        )
        context.restoreGState()

        guard let image = context.makeImage() else {
            throw RenderError.bitmapContextUnavailable
        }

        return image
    }

    /// The bitmap of a page whose bytes did not arrive, under
    /// `UnfetchedPagePolicy.placeholder`: a white sheet of the size a page
    /// with nothing on it is drawn at, "Rendering error" in the middle.
    static func placeholderImage(pageSize: CGSize, scale: CGFloat, grayscale: Bool) throws -> CGImage {
        let blank = RMPage(strokes: [], skippedBlocks: 0)
        let bounds = contentBounds(of: blank, pageSize: pageSize, edge: .uncut, geometry: nil)
        let sheet = grownSheet(from: bounds, floor: pageSize, scale: 1)
        let context = try whiteBitmap(sheet: sheet, scale: scale, grayscale: grayscale)
        UnfetchedPlaceholder.draw(on: CGRect(x: 0, y: 0, width: context.width, height: context.height), in: context)

        guard let image = context.makeImage() else {
            throw RenderError.bitmapContextUnavailable
        }

        return image
    }

    /// A white bitmap for a sheet of `sheet` units at `scale` pixels a unit.
    private static func whiteBitmap(sheet: CGSize, scale: CGFloat, grayscale: Bool) throws -> CGContext {
        // Weighed as floating point before a single `Int(_:)`: the sheet
        // follows the ink, the ink is the file's, and a stroke at y = 1e30
        // makes a height no `Int` holds — a trap, not a failure. A `scale`
        // that is not a number is refused the same way.
        let wide = (sheet.width * scale).rounded()
        let high = (sheet.height * scale).rounded()
        let ceiling = CGFloat(maximumPagePixels)

        guard wide.isFinite, high.isFinite, abs(wide) <= ceiling, abs(high) <= ceiling, wide * high <= ceiling else {
            RMRenderLog.pageError("render: a page of \(wide)×\(high) pixels is past what is drawn")
            throw RenderError.bitmapContextUnavailable
        }

        let width = max(1, Int(wide))
        let height = max(1, Int(high))
        // Grey at one byte a pixel where the caller reads ink and no colour:
        // a page of a Paper Pro is 31 MB in RGBA and 8 in grey, and a
        // recogniser holds a whole notebook of them at once.
        let bytesPerRow = width * (grayscale ? 1 : 4)
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: grayscale ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: (grayscale ? CGImageAlphaInfo.none : CGImageAlphaInfo.premultipliedLast).rawValue
            )
        else {
            throw RenderError.bitmapContextUnavailable
        }

        // White sheet: Vision is happier on ink over paper than on ink over
        // transparent black, and a notebook page is white on the tablet.
        if grayscale {
            context.setFillColor(gray: 1, alpha: 1)
        } else {
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        }

        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    /// The pages as a PDF written straight to `url`.
    ///
    /// A host may run the drawing under a tight memory limit, and a big
    /// notebook holds its parsed pages and its attachments while it draws.
    /// Handing the output back as `Data` for the caller to write adds the
    /// whole document to that on top — the same reason `AnnotatedPDFRenderer`
    /// consumes a URL. Anything already at `url` is replaced.
    public static func pdf(
        pages: [RMPage],
        pageSize: CGSize = defaultPageSize,
        paper: PaperSize = .a4,
        assets: [String: Data] = [:],
        author: String? = nil,
        to url: URL
    ) throws {
        let staged = try StagedPDF(for: url)
        try pdf(
            pages: pages, pageSize: pageSize, paper: paper, assets: assets, author: author,
            into: PDFSink(url: staged.url))
        try staged.install(at: url)
    }

    /// Draws `pages` into `sink` as a PDF.
    private static func pdf(
        pages: [RMPage],
        pageSize: CGSize,
        paper: PaperSize,
        assets: [String: Data],
        author: String?,
        into sink: PDFSink
    ) throws {
        let output = try PDFPages(sink: sink, pageSize: pageSize, paper: paper, author: author)
        let images = PageImages(bytes: assets)

        // An empty notebook must still produce a file that opens.
        for page in pages.isEmpty ? [RMPage(strokes: [], skippedBlocks: 0)] : pages {
            // A caller may cancel a render it does not need, and drawing is
            // the long part of it. Asked here
            // rather than inside a page: a page is a bounded piece of work,
            // and stopping between two of them costs nothing to reason about.
            try Task.checkCancellation()
            try output.draw(page, images: images)
        }

        try output.close()
    }

    /// A notebook's PDF written a page at a time.
    ///
    /// Apart from the loop above so that a caller can hand the pages over as
    /// it comes to them: `NotebookRenderer` parses a page when it is drawn and
    /// lets it go once it has been, and a list of every page parsed — what
    /// the loop above takes — is the memory that keeps a long notebook from
    /// being exported at all. Not `Sendable`: it is a `CGContext`, and it is
    /// used from the one task that made it.
    ///
    /// A page is drawn in two halves. Its ink — the strokes after the last
    /// thing only CoreGraphics draws (`inkSplit(of:images:)`) — is written
    /// apart by `Sheets.prepare`, which touches nothing shared and so runs
    /// on as many pages at once as the caller likes; CoreGraphics draws the
    /// rest, the template and the typed text and the pictures, here, a page
    /// at a time. The ink is appended after CoreGraphics' drawing of the
    /// page when the document is closed (`InkUpdate`), and the page paints
    /// what CoreGraphics drawing it all would have painted.
    ///
    /// A template is the same drawing on every page that draws it under the
    /// same transform onto the same sheet — most pages of a notebook — and
    /// CoreGraphics draws it afresh on each: a dotted page is thousands of
    /// dots, printed one number at a time on the one thread that draws, and
    /// written into the file again for every page. So the second page to
    /// draw a template alike has it drawn once, alone, on a page of its own,
    /// and from then on every page that draws it alike starts with that
    /// drawing as a Form (`InkUpdate.share`) and CoreGraphics leaves it out.
    /// A Form is its operators run where it is drawn, and these are the
    /// operators CoreGraphics prints for the template at the start of the
    /// page, so the page paints what it painted; what CoreGraphics draws
    /// after it starts from the state it would have started from.
    final class PDFPages {
        /// What a page's sheet is worked out from: the same for every page
        /// of the document, and all a page's preparation needs.
        struct Sheets: Sendable {
            /// The tablet's canvas.
            let pageSize: CGSize
            /// The paper's size in points.
            let paperSize: CGSize
            /// The factor from canvas units to points.
            let scale: CGFloat

            /// `page` made ready to draw: its sheet measured and its ink
            /// written. Touches nothing but the page.
            func prepare(_ page: RMPage) -> Prepared {
                // The sheet is worked out per page. One sheet for the whole
                // notebook would mean that a single page written far down
                // squeezes all the others: on a three-page document the scale
                // would fall to 20%. Exported PDFs do the same — their pages
                // differ in height while the scale stays put.
                let geometry = page.text.map { TextGeometry($0, pageSize: pageSize) }
                let bounds = contentBounds(of: page, pageSize: pageSize, edge: .ribbon, geometry: geometry)
                let sheet = grownSheet(from: bounds, floor: paperSize, scale: scale)
                let placement = placement(of: bounds, on: sheet, scale: scale)
                let ink = writtenInk(
                    of: page, pageSize: pageSize, geometry: geometry, box: CGRect(origin: .zero, size: sheet)
                ) { $0.concatenate(placement) }
                return Prepared(
                    page: page, bounds: bounds, sheet: sheet, split: ink.split, highlights: ink.highlights, ink: ink.ink
                )
            }
        }

        /// A page made ready to draw, by `Sheets.prepare`.
        struct Prepared: Sendable {
            /// The parsed page.
            let page: RMPage
            /// The page's content box on its sheet.
            let bounds: CGRect
            /// The size of the page's sheet.
            let sheet: CGSize
            /// Where CoreGraphics' strokes end and the written ink begins.
            let split: Int
            /// Whether the highlights are written with the ink rather than
            /// drawn by CoreGraphics.
            let highlights: Bool
            /// The page's ink, written apart, or `nil` where there is none.
            let ink: PreparedInk?
        }

        /// The context the pages are drawn with.
        private let context: CGContext
        /// The sink the context writes to.
        private let sink: PDFSink
        /// The update that appends the ink to the pages.
        private let update = InkUpdate()
        /// The document's sheet measures.
        let sheets: Sheets
        /// How many pages have been drawn.
        private var drawn = 0

        /// What makes two pages' templates the same drawing: the template,
        /// and the content box and sheet its transform and extent are
        /// worked out from — the page's size and scale are the document's.
        private struct TemplateKey: Hashable {
            /// The template.
            let template: Template
            /// The content box, as bit patterns, so that the key hashes exactly.
            let bounds: [UInt64]
            /// The sheet size, as bit patterns, so that the key hashes exactly.
            let sheet: [UInt64]

            /// Creates the key of `template` on a page of `bounds` and `sheet`.
            init(_ template: Template, bounds: CGRect, sheet: CGSize) {
                self.template = template
                self.bounds = [bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height]
                    .map { Double($0).bitPattern }
                self.sheet = [sheet.width, sheet.height].map { Double($0).bitPattern }
            }
        }

        /// A template drawn once: its index in the update, and what
        /// drawing it had to say (`TemplateRenderer.drawReportingProblems`),
        /// said again for every page that shows it.
        private struct SharedTemplate {
            /// The template's index in the update.
            let index: Int
            /// The problems its drawing reported.
            let problems: [String]
        }

        /// The templates drawn once, and those seen once: a template is
        /// shared from the second page that draws it alike, so a page whose
        /// sheet is its own costs nothing more than it did.
        private var sharedTemplates: [TemplateKey: SharedTemplate] = [:]
        /// The keys of the templates seen on one page so far.
        private var seenTemplates: Set<TemplateKey> = []
        /// How many templates a document shares at most: each is held until
        /// the document is closed, and pages that grow alike are few.
        private static let sharedTemplateLimit = 64

        /// Creates a writer of pages onto `sink`, on `paper`, for a canvas of `pageSize`.
        init(sink: PDFSink, pageSize: CGSize, paper: PaperSize, author: String?) throws {
            // The page canvas decides the sheet only for the "as tablet" paper:
            // each tablet model declares its own canvas.
            let paperSize = paper.points(forCanvas: pageSize)
            var mediaBox = CGRect(origin: .zero, size: paperSize)
            let info = PDFDocumentInfo.dictionary(author: author)

            guard let consumer = sink.consumer(), let context = CGContext(consumer: consumer, mediaBox: &mediaBox, info)
            else {
                throw RenderError.pdfContextUnavailable
            }

            self.context = context
            self.sink = sink
            // The scale is set by the width and is one for the whole document:
            // the tablet's page fits exactly into the width of the chosen sheet.
            // That way nothing is squeezed — exactly as in exported PDFs, where
            // every page carries one and the same coefficient.
            sheets = Sheets(pageSize: pageSize, paperSize: paperSize, scale: paperSize.width / pageSize.width)
        }

        /// Prepares and draws `page`.
        func draw(_ page: RMPage, images: PageImages) throws {
            try draw(sheets.prepare(page), images: images)
        }

        /// A prepared page drawn: CoreGraphics' half now, the ink when the
        /// document is closed.
        func draw(_ prepared: Prepared, images: PageImages) throws {
            let pageSize = sheets.pageSize
            let geometry = prepared.page.text.map { TextGeometry($0, pageSize: pageSize) }
            let template = try sharedTemplate(of: prepared)
            context.beginPDFPage(pageInfo(mediaBox: CGRect(origin: .zero, size: prepared.sheet)))
            context.saveGState()
            context.concatenate(placement(of: prepared.bounds, on: prepared.sheet, scale: sheets.scale))
            PageRenderer.draw(
                prepared.page, in: context, pageSize: pageSize, bounds: prepared.bounds, images: images,
                geometry: geometry, templateIsArtifact: true, inkSplit: prepared.split,
                writtenHighlights: prepared.highlights, sharedTemplate: template?.problems, masks: update.masks
            )
            context.restoreGState()
            context.endPDFPage()
            try update.append(prepared.ink, template: template?.index, page: drawn)
            drawn += 1
        }

        /// The page's template drawn once for the document, where it is
        /// drawn alike on a page before this one; `nil` where this page
        /// draws it itself, or has none.
        private func sharedTemplate(of prepared: Prepared) throws -> SharedTemplate? {
            // A template marked as an artifact is marked in the page's own
            // content, around its drawing; a Form would take it out of it.
            #if RMRENDER_PDF_TAGGING
                return nil
            #else
                guard let shown = shownTemplate(of: prepared.page) else { return nil }

                let key = TemplateKey(shown.template, bounds: prepared.bounds, sheet: prepared.sheet)

                if let shared = sharedTemplates[key] { return shared }

                guard !seenTemplates.insert(key).inserted, sharedTemplates.count < Self.sharedTemplateLimit else {
                    return nil
                }

                let drawing = try templateDrawing(shown.template, bounds: prepared.bounds, sheet: prepared.sheet)
                let native = try PDFOverlayWriter().native(drawing.pdf)

                guard case .stream(var dictionary, let content) = native.form else { return nil }

                // A Form is clipped to its box, and a box that is the page's
                // clips a pixel the page's edge runs through a second time: it
                // came out lighter there. The page clips the drawing to itself
                // anyway, so the box stands well clear of it.
                let side = Double(max(prepared.sheet.width, prepared.sheet.height))
                dictionary["BBox"] = .array(
                    [-side, -side, Double(prepared.sheet.width) + side, Double(prepared.sheet.height) + side].map(
                        PDFObject.real)
                )
                let form = PDFOverlayWriter.PreparedPage.Native(
                    objects: native.objects, form: .stream(dictionary: dictionary, data: content),
                    fingerprints: native.fingerprints
                )
                let shared = SharedTemplate(index: update.share(form), problems: drawing.problems)
                sharedTemplates[key] = shared
                seenTemplates.remove(key)
                return shared
            #endif
        }

        /// `template` drawn alone onto a page of `sheet` as `draw` draws it
        /// onto a page of content `bounds`, into a PDF of that one page, and
        /// what the drawing had to say of it, sorted as `TemplateRenderer`
        /// sorts it.
        private func templateDrawing(
            _ template: Template, bounds: CGRect, sheet: CGSize
        ) throws -> (pdf: Data, problems: [String]) {
            guard let data = CFDataCreateMutable(nil, 0) else { throw RenderError.pdfContextUnavailable }

            let sink = PDFSink(data: data)
            var box = CGRect(origin: .zero, size: sheet)

            guard let consumer = sink.consumer(), let context = CGContext(consumer: consumer, mediaBox: &box, nil)
            else {
                throw RenderError.pdfContextUnavailable
            }

            context.beginPDFPage(pageInfo(mediaBox: box))
            context.saveGState()
            context.concatenate(placement(of: bounds, on: sheet, scale: sheets.scale))
            let problems = TemplateRenderer.drawReportingProblems(
                template, in: context, size: sheets.pageSize,
                extent: templateExtent(pageSize: sheets.pageSize, bounds: bounds)
            )
            context.restoreGState()
            context.endPDFPage()
            context.closePDF()
            try sink.close()
            return (data as Data, problems.messages.sorted())
        }

        /// A page whose bytes did not arrive, under
        /// `UnfetchedPagePolicy.placeholder`: a plain sheet of the size a page
        /// with nothing on it is drawn at — no template, so that it cannot be
        /// taken for a page nobody wrote on — and "Rendering error" in the
        /// middle. It has no ink to append, and takes its number all the same.
        func drawPlaceholder() {
            let sheet = sheets.prepare(RMPage(strokes: [], skippedBlocks: 0)).sheet
            let box = CGRect(origin: .zero, size: sheet)
            context.beginPDFPage(pageInfo(mediaBox: box))
            UnfetchedPlaceholder.draw(on: box, in: context)
            context.endPDFPage()
            drawn += 1
        }

        /// The document finished: CoreGraphics' half closed, the ink
        /// appended.
        func close() throws {
            context.closePDF()
            try update.finish(into: sink)
            try sink.close()
        }
    }

    /// The transform a context is left with by `apply`, from a fresh one's.
    /// A one-pixel bitmap does the arithmetic: a context's transform is
    /// worked the same whatever it draws into, and its own starts where a
    /// PDF page's does, at the identity.
    static func contextTransform(_ apply: (CGContext) -> Void) -> CGAffineTransform? {
        guard
            let context = CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), context.ctm.isIdentity
        else { return nil }
        apply(context)
        return context.ctm
    }

    /// The sheet size for one PDF page.
    ///
    /// The context is created with a single `mediaBox` for the whole
    /// document, and it can be overridden only here, by the page's
    /// dictionary. The value goes as `CFData` holding the bytes of a
    /// `CGRect`, otherwise CoreGraphics silently ignores it.
    private static func pageInfo(mediaBox: CGRect) -> CFDictionary {
        var box = mediaBox
        let data = withUnsafeBytes(of: &box) { raw in
            CFDataCreate(nil, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
        return [kCGPDFContextMediaBox as String: data as Any] as CFDictionary
    }

    /// Draw a page's contents into a context already placed in `.rm` space.
    ///
    /// `inkSplit` stops the strokes there: the rest are written apart
    /// (`writeInk`) and appended after what is drawn here, which is the page
    /// up to them (`inkSplit(of:images:)`). `writtenHighlights` leaves the
    /// highlights out the same way, written with that ink
    /// (`writesHighlights(of:split:images:)`). `masks` is the document's record
    /// of the grain masks drawn so far, for a PDF whose ink is partly
    /// written apart — see `InkMaskLedger`.
    ///
    /// Internal rather than private because `AnnotatedPDFRenderer` puts the
    /// same strokes onto a page of an imported PDF. The alternative would be
    /// a second copy of the stroke drawing — the most intricate part of the
    /// renderer (the eraser, the order of point fields, the text anchors),
    /// and a copy would have to be corrected twice.
    static func draw(
        _ page: RMPage,
        in context: CGContext,
        pageSize: CGSize,
        bounds: CGRect,
        images pictures: PageImages = PageImages(),
        inkOnly: Bool = false,
        geometry laidOut: TextGeometry? = nil,
        templateIsArtifact: Bool = false,
        inkSplit: Int? = nil,
        writtenHighlights: Bool = false,
        sharedTemplate: [String]? = nil,
        masks: InkMaskLedger? = nil
    ) {
        // The template comes first: the handwriting is drawn over it, as on
        // the tablet.
        drawTemplate(
            of: page, in: context, pageSize: pageSize, bounds: bounds,
            templateIsArtifact: templateIsArtifact, sharedTemplate: sharedTemplate
        )

        // Where the typed text lands: worked out once, and read twice — the
        // text is drawn from it, and so is the handwriting anchored to that
        // text. A caller that measured the page for its sheet hands the
        // layout in, so a page is laid out once, not once per question.
        let geometry = laidOut ?? page.text.map { TextGeometry($0, pageSize: pageSize) }

        // Typed text goes under the handwriting, as on the tablet: notes are
        // written over the text, not beneath it.
        if let geometry, !inkOnly {
            draw(geometry, in: context, pageSize: pageSize)
        }

        // The marker goes under the handwriting and over the page, the way it
        // does on the tablet.
        //
        // Multiply, not transparency, and that matches exported PDFs rather
        // than being chosen: the text under a highlight keeps
        // its red and green and loses only blue — (55,55,55) becomes
        // (55,55,26). Alpha would lighten the letters instead, which reads as
        // a washed-out page rather than a highlight.
        if !page.highlights.isEmpty, !inkOnly, !writtenHighlights {
            context.saveGState()
            context.setBlendMode(.multiply)

            for highlight in page.highlights {
                let rgb = highlight.rgb
                context.setFillColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)

                for rectangle in highlight.rectangles {
                    context.fill(band(rectangle, pageSize: pageSize))
                }
            }

            context.restoreGState()
        }

        context.setLineCap(.round)
        context.setLineJoin(.round)

        // The images share the scene's sequence with the strokes, and the
        // z-order is the sequence: an image can lie over some strokes and
        // under others. `strokesBefore` is its place in that sequence.
        let placed = strokes(of: page, geometry: geometry)
        let placedImages = inkOnly ? [] : images(of: page, geometry: geometry)
        // The strokes from `split` on are written apart (`writeInk`); they
        // come after everything drawn here, so what is drawn here is the
        // page up to them.
        let split = min(inkSplit ?? placed.count, placed.count)
        var nextImage = 0
        func drawImages(before position: Int) {
            while nextImage < placedImages.count,
                placedImages[nextImage].strokesBefore <= position
            {
                drawImage(placedImages[nextImage], images: pictures, in: context, pageSize: pageSize)
                nextImage += 1
            }
        }

        let erasers = split > 0 ? Self.erasers(of: placed, pageSize: pageSize) : []
        // The pieces an eraser left of one shader stroke share a layer: drawn
        // opaque inside it, and the layer is darkened onto the page once at
        // the stroke's own alpha, so the pieces read as the one stroke they
        // were and do not deepen where they meet. They are kept together by
        // `sourceId` — and only they are: two shader strokes that merely
        // cross do deepen in an export,
        // a band of `opacity 0.4` going to `0.57` where two meet and `0.69`
        // where three do (an SVG export of a live page).
        //
        // Anything else between them — another tool, another source, a
        // picture — closes the layer: the z-order is the sequence, and a layer
        // reaching past a pen line would lift the shader over it.
        var sharedLayer: SceneItemID?
        func closeSharedLayer() {
            guard sharedLayer != nil else { return }

            context.endTransparencyLayer()
            context.restoreGState()
            sharedLayer = nil
        }

        for (position, stroke) in placed.enumerated().prefix(split) {
            if nextImage < placedImages.count, placedImages[nextImage].strokesBefore <= position {
                closeSharedLayer()
            }

            drawImages(before: position)
            let layer = sharedLayerKey(of: stroke)

            if layer != sharedLayer {
                closeSharedLayer()

                if let layer {
                    context.saveGState()
                    context.setBlendMode(.darken)
                    context.setAlpha(stroke.alpha)
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                    sharedLayer = layer
                }
            }

            paint(
                of: stroke, at: position, pageSize: pageSize, erasers: erasers, inSharedLayer: layer != nil
            )?.draw(in: context, masks: masks)
        }

        closeSharedLayer()
        drawImages(before: Int.max)
    }

    /// An image on the page, placed by its four vertices.
    ///
    /// The vertices map the texture onto the sheet: `(x, y)` says where a
    /// corner stands, `(u, v)` which point of the image is pinned there — so
    /// one and the same quad moves, scales, crops and turns. The transform is
    /// solved on three corners; the fourth follows, because the format writes
    /// parallelograms (indexes `0 1 2 2 3 0`).
    ///
    /// An image whose bytes are missing, or do not decode, leaves a hole and
    /// a log line — the document still comes out.
    private static func drawImage(
        _ image: PageImage,
        images: PageImages,
        in context: CGContext,
        pageSize: CGSize
    ) {
        guard image.vertices.count == 4 else { return }

        let decoded: CGImage

        if let ready = images.decoded[image.file] {
            decoded = ready
        } else {
            guard let data = images.bytes[image.file] else {
                RMRenderLog.pageError(
                    "render: no bytes for an image of the page — a hole where it stood"
                )
                return
            }

            guard let fresh = decodeImage(data) else {
                RMRenderLog.pageError(
                    "render: the bytes of an image of the page do not decode — a hole where it stood"
                )
                return
            }

            decoded = fresh
        }

        let v = image.vertices
        let p0 = convert(x: v[0].x, y: v[0].y, pageSize: pageSize)
        let p1 = convert(x: v[1].x, y: v[1].y, pageSize: pageSize)
        let p2 = convert(x: v[2].x, y: v[2].y, pageSize: pageSize)
        let p3 = convert(x: v[3].x, y: v[3].y, pageSize: pageSize)

        // The affine map (u, v) → point: basis vectors from two edges.
        let du1 = v[1].u - v[0].u
        let dv1 = v[1].v - v[0].v
        let du3 = v[3].u - v[0].u
        let dv3 = v[3].v - v[0].v
        let det = du1 * dv3 - du3 * dv1

        guard abs(det) > .ulpOfOne else { return }

        let alongU = (
            x: (Double(p1.x - p0.x) * dv3 - Double(p3.x - p0.x) * dv1) / det,
            y: (Double(p1.y - p0.y) * dv3 - Double(p3.y - p0.y) * dv1) / det
        )
        let alongV = (
            x: (Double(p3.x - p0.x) * du1 - Double(p1.x - p0.x) * du3) / det,
            y: (Double(p3.y - p0.y) * du1 - Double(p1.y - p0.y) * du3) / det
        )

        context.saveGState()
        // The quad clips: a cropped capture shows only its own part of the
        // texture, and the clip is what enforces that.
        context.beginPath()
        context.addLines(between: [p0, p1, p2, p3])
        context.closePath()
        context.clip()

        // Where uv (0, 0) lands, so the whole texture can be drawn as the
        // unit square of uv space.
        let origin = (
            x: Double(p0.x) - v[0].u * alongU.x - v[0].v * alongV.x,
            y: Double(p0.y) - v[0].u * alongU.y - v[0].v * alongV.y
        )
        context.concatenate(
            CGAffineTransform(
                a: alongU.x, b: alongU.y,
                c: alongV.x, d: alongV.y,
                tx: origin.x, ty: origin.y
            )
        )
        // v counts down the texture and CoreGraphics draws images with their
        // top row at the rectangle's top in a y-up space — one flip settles
        // the two.
        context.translateBy(x: 0, y: 1)
        context.scaleBy(x: 1, y: -1)
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        context.restoreGState()
    }

    /// The pictures a page's images are drawn from, by file name.
    ///
    /// Two ways in, because there are two kinds of caller. A render of a
    /// whole document checks its attachments before it draws a page
    /// (`PageAssets.decoded`), and that check is a decode: the images it made
    /// are handed in as they are, so a picture shown on a hundred pages is
    /// not decoded a hundred and one times. A caller that hands bytes in —
    /// the public entry points here — has them decoded where they are drawn,
    /// as before, a hole and a log line for any that do not.
    struct PageImages: Sendable {
        /// The decoded images, by file name.
        var decoded: [String: CGImage] = [:]
        /// The bytes of the images that were handed in undecoded, by file name.
        var bytes: [String: Data] = [:]
    }

    /// How many pixels an attachment may unpack to before it is refused.
    ///
    /// Compression is why there has to be a number here at all: a few hundred
    /// kilobytes of flat colour is a 30000×30000 PNG, and unpacking one costs
    /// about 3.6 GB. A host may run the drawing in a process that is killed
    /// for memory long before that — so one broken attachment would take
    /// the whole render down rather than leave a hole on one page.
    ///
    /// 64 megapixels is around 256 MB unpacked and about sixteen times a
    /// tablet's panel: a capture or an insertion cannot reach it.
    static let maximumImagePixels = 64_000_000

    /// How many bytes of attachments one document may hold at once.
    ///
    /// The pixel ceiling above guards the unpacking; this guards the holding.
    /// Attachments are fetched into a dictionary before a single page is
    /// drawn, so a document listing a hundred large ones costs their sum in
    /// the extension before the ceiling is ever consulted. Whatever does not
    /// fit leaves a hole on its page, which is the same outcome as bytes that
    /// failed to download — a case the drawing already knows how to survive.
    public static let maximumAssetBytes = 256 << 20

    /// The attachment's bytes as an image. PNG and JPEG are what the format
    /// carries — captures as PNG, insertions as what was inserted.
    static func decodeImage(_ data: Data) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }

        let decoded: CGImage?
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            decoded = CGImage(
                pngDataProviderSource: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        } else if data.starts(with: [0xFF, 0xD8]) {
            decoded = CGImage(
                jpegDataProviderSource: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        } else {
            decoded = nil
        }

        guard let image = decoded else { return nil }

        // The measurements come off the header, so this is asked before a
        // single row is unpacked: the picture is rasterized where it is drawn.
        let pixels = image.width.multipliedReportingOverflow(by: image.height)

        guard image.width > 0, image.height > 0,
            !pixels.overflow, pixels.partialValue <= maximumImagePixels
        else {
            RMRenderLog.pageError(
                "render: an image of \(image.width)×\(image.height) is past what is drawn — a hole where it stood"
            )
            return nil
        }

        return image
    }

    /// The colour of ink.
    static let inkColour = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    /// The page's images in the sheet's own coordinates, for the same two
    /// readers as `strokes(of:geometry:)`: the drawing, and the sheet
    /// measurement. An image fastened to the text counts its vertices from
    /// the pen at its anchor, and only the layout knows where that is.
    static func images(of page: RMPage, geometry: TextGeometry?) -> [PageImage] {
        guard let geometry else { return page.images }

        return geometry.placing(page.images)
    }

    /// The images as they land, for measuring rather than for drawing — the
    /// image half of `placedStrokes`, public for the same reason.
    public static func placedImages(of page: RMPage, pageSize: CGSize = defaultPageSize) -> [PageImage] {
        images(of: page, geometry: page.text.map { TextGeometry($0, pageSize: pageSize) })
    }

    /// A page's coordinates run from the centre horizontally and top to
    /// bottom vertically, while a PDF counts from the bottom left corner.
    static func convert(_ point: StrokePoint, pageSize: CGSize = defaultPageSize) -> CGPoint {
        convert(x: Double(point.x), y: Double(point.y), pageSize: pageSize)
    }

    /// The same conversion for a point of a stroke's outline.
    static func convert(_ point: CGPoint, pageSize: CGSize = defaultPageSize) -> CGPoint {
        convert(x: Double(point.x), y: Double(point.y), pageSize: pageSize)
    }

    /// The same conversion for a bare pair of coordinates: the text block
    /// gives its origin as one, not as a stroke point.
    static func convert(x: Double, y: Double, pageSize: CGSize = defaultPageSize) -> CGPoint {
        CGPoint(
            x: CGFloat(x) + pageSize.width / 2,
            y: pageSize.height - CGFloat(y)
        )
    }
}
