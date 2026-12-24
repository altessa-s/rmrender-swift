// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import CoreGraphics
import CoreText
import Foundation
import RMLines
import RMMarks

/// The page template under the ink: which one a page shows, how far it
/// reaches, and the artifact mark it is drawn inside.
extension PageRenderer {
    /// The page's template under where its ink goes, unless the user hid
    /// it, marked as an artifact on a PDF page where the system offers the
    /// mark (`templateIsArtifact`). A template the document draws once for
    /// every page alike (`sharedTemplate`) is not drawn here; only its
    /// problems are said again.
    static func drawTemplate(
        of page: RMPage,
        in context: CGContext,
        pageSize: CGSize,
        bounds: CGRect,
        templateIsArtifact: Bool,
        sharedTemplate: [String]?
    ) {
        // Not drawn when the user hid it — the flag is the page's own
        // (`RMPage.backgroundVisible`), and drawing a hidden template shows
        // what was put away. A template the document draws once for every
        // page that draws it alike (`PDFPages`) is not drawn here; what that
        // drawing had to say is said again, as drawing it here would have.
        if let (name, template) = shownTemplate(of: page) {
            warnIfLandscape(template, named: name, pageSize: pageSize)

            if let problems = sharedTemplate {
                for message in problems { RMRenderLog.templateError("template \(template.name): \(message)") }
            } else {
                // On a PDF page the ruling is marked as an artifact where the
                // system offers the mark: lines and dots are not content, and
                // a reader that reflows, extracts or searches the page leaves
                // them out. A bitmap has no such mark and is not offered one.
                let marked = templateIsArtifact && Self.markTemplateAsArtifact(in: context)
                TemplateRenderer.draw(
                    template, in: context, size: pageSize, extent: templateExtent(pageSize: pageSize, bounds: bounds)
                )
                #if RMRENDER_PDF_TAGGING
                    if marked, #available(macOS 27, *) { context.endMarkedContentSequence() }
                #endif
            }
        }
    }

    /// The template a page shows: the one it names, unless the user hid it
    /// (`RMPage.backgroundVisible`) or the source has none by that name.
    static func shownTemplate(of page: RMPage) -> (name: String, template: Template)? {
        guard page.backgroundVisible, let name = page.templateName,
            let template = TemplateStore.shared.template(named: name)
        else { return nil }

        return (name, template)
    }

    /// The canvas is turned by the document's own orientation field and by
    /// nothing else (`NotebookRenderer.canvas`), so a page can end up upright
    /// while carrying a template written for the long edge — a document
    /// switched back to portrait keeps the templates its pages were given.
    /// Such a template runs off the right-hand edge, and drawing the page is
    /// the only place that can see it coming. Said out loud rather than
    /// worked around: turning the canvas on the template's say-so would
    /// contradict the document.
    private static func warnIfLandscape(_ template: Template, named name: String, pageSize: CGSize) {
        guard template.isLandscape, pageSize.height > pageSize.width else { return }

        RMRenderLog.templateError(
            """
            landscape template \(name) on an upright \
            \(pageSize.width)×\(pageSize.height) page — \
            its right-hand side will be cut off
            """
        )
    }

    /// What a template has to fill on a page of content `bounds`.
    ///
    /// The template's dimensions are the page's dimensions: all its insets
    /// are worked out from them. Yet it has to fill the whole sheet,
    /// including what grew below the page edge, otherwise there would be no
    /// lines under what is written there. Exported PDFs do the same: the
    /// ruling runs to the very bottom of the grown canvas.
    ///
    /// Fenced at `maximumCanvasSide`, though: the extent follows the ink, the
    /// ink is the file's, and a stroke a billion units down would have the
    /// ruling repeated ten thousand times each way — a hundred million cells
    /// of a dot grid written into one page.
    static func templateExtent(pageSize: CGSize, bounds: CGRect) -> CGSize {
        CGSize(
            width: min(max(pageSize.width, bounds.maxX), maximumCanvasSide),
            height: min(pageSize.height - bounds.minY, maximumCanvasSide)
        )
    }

    /// Opens the artifact mark, and says whether it did: only where the
    /// system has the mark to offer.
    ///
    /// Behind a compilation condition and not behind `#available` alone, and
    /// that distinction is the whole point: `#available` is a *runtime* test,
    /// and the compiler must still resolve the symbol against the SDK it is
    /// given. `beginNonStructuralMarkedContentSequence` arrived in the macOS 27
    /// SDK, so a toolchain older than that fails to build this file at all —
    /// which is what happens on every runner image offered today, and is how
    /// CI found it.
    ///
    /// Off by default, therefore: a clone and CI compile without the mark, and
    /// a build that has the SDK opts in.
    ///
    ///     swift build -Xswiftc -DRMRENDER_PDF_TAGGING
    ///
    /// What is lost when it is off is not the drawing but its description: the
    /// ruling is then ordinary content, so a reader that reflows, extracts or
    /// searches the page reads the lines along with the writing.
    private static func markTemplateAsArtifact(in context: CGContext) -> Bool {
        #if RMRENDER_PDF_TAGGING
            guard #available(macOS 27, *) else { return false }

            context.beginNonStructuralMarkedContentSequence(.artifact)
            return true
        #else
            false
        #endif
    }
}
