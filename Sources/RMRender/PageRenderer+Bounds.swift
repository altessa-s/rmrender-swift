// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import CoreGraphics
import CoreText
import Foundation
import RMLines
import RMMarks

/// How far a page's content reaches, and the sheet and placement that
/// follow from it.
extension PageRenderer {
    /// The sheet a page's content needs: at least `floor`, grown to whatever
    /// `bounds` — `contentBounds`'s answer — comes back past it.
    ///
    /// Whole points, because that is what exports carry: every one of
    /// the 23 different boxes in a Move export of the corpus is a whole
    /// number, and each is its sheet in units times the unit, rounded —
    /// 1458.303 × 0.317181 = 462.545 comes back as 463, and 820.295 ×
    /// 0.317181 = 260.182 as 260. Rounded here rather than in `placement`:
    /// the box is what gets rounded, the content keeps the scale it was
    /// drawn at.
    /// Internal rather than private because `PageMarks` measures the same
    /// sheet: a band is answered in fractions of the bitmap this sizes, and
    /// a second copy of the sizing would put the bands a little beside the
    /// pixels they were taken from.
    static func grownSheet(from bounds: CGRect, floor: CGSize, scale: CGFloat) -> CGSize {
        CGSize(
            width: max(floor.width, bounds.width * scale).rounded(),
            height: max(floor.height, bounds.height * scale).rounded()
        )
    }

    /// The transform that places the content on the sheet without distorting
    /// the proportions. Reachable for the same reason as `grownSheet`: a mark
    /// is turned into fractions of the bitmap by reading this back.
    ///
    /// The scale comes from outside and does not depend on the content:
    /// horizontally the content is centred, vertically it is pressed to the
    /// top. The top rather than the centre, because the sheet grows downwards
    /// to fit what is written below the page edge, and the template has to
    /// begin where the page begins.
    static func placement(of bounds: CGRect, on sheet: CGSize, scale: CGFloat) -> CGAffineTransform {
        guard bounds.width > 0, bounds.height > 0 else { return .identity }

        let dx = (sheet.width - bounds.width * scale) / 2 - bounds.minX * scale
        let dy = sheet.height - bounds.maxY * scale
        return CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
    }

    /// The rectangle that has to land on the sheet: the page itself and
    /// everything drawn beyond it.
    ///
    /// The page is always included, otherwise a short note in a corner would
    /// give a sheet the size of that note, with no margins and no template
    /// around it.
    static func contentBounds(
        of page: RMPage,
        pageSize: CGSize,
        edge: InkEdge,
        geometry laidOut: TextGeometry? = nil
    ) -> CGRect {
        let sheet = CGRect(origin: .zero, size: pageSize)
        // The same layout the drawing uses, and for the same two reasons: the
        // handwriting anchored to the text has to be positioned where it will be
        // drawn, and the text's own depth is a matter of how often it wraps.
        // Handed in where the caller goes on to draw, so it is laid out once.
        let geometry = laidOut ?? page.text.map { TextGeometry($0, pageSize: pageSize) }
        var extent = ContentExtent(bounds: sheet)
        addStrokes(of: page, geometry: geometry, pageSize: pageSize, edge: edge, to: &extent)
        addImages(of: page, geometry: geometry, pageSize: pageSize, to: &extent)
        extent.inkFloor = extent.bounds.minY
        addText(of: page, geometry: geometry, pageSize: pageSize, sheet: sheet, edge: edge, to: &extent)
        let squared = squareSideways(&extent, pageSize: pageSize, sheet: sheet, edge: edge)
        addFoot(&extent, sheet: sheet, edge: edge)
        cutOverhang(&extent, sheet: sheet, edge: edge, squared: squared)
        addMargin(&extent, sheet: sheet, edge: edge)
        return extent.bounds
    }

    /// What `contentBounds` gathers as it goes: the rectangle so far, and the
    /// reach of the centreline kept apart from it.
    ///
    /// What carries a sheet downwards is where the pen went, not how wide its
    /// band was: a stroke that ends on the last unit of the page puts half a
    /// ribbon past the edge, and an export does not grow the sheet for it. The
    /// reach to either side and upwards is kept for the same reason.
    private struct ContentExtent {
        /// The page and everything drawn beyond it, so far.
        var bounds: CGRect
        /// The deepest centreline point.
        var deepest: Double?
        /// The highest centreline point.
        var highest: Double?
        /// The leftmost centreline point.
        var leftmost: Double?
        /// The rightmost centreline point.
        var rightmost: Double?
        /// The lowest edge the ink and images reach, before the text adds
        /// its own.
        var inkFloor: Double?
        /// The edge the typed text asks for under the ribbon rule, or nil
        /// without text.
        var textFloor: Double?

        /// Counts `location` into the reach of the centreline.
        mutating func reach(_ location: CGPoint) {
            deepest = min(deepest ?? location.y, location.y)
            highest = max(highest ?? location.y, location.y)
            leftmost = min(leftmost ?? location.x, location.x)
            rightmost = max(rightmost ?? location.x, location.x)
        }
    }

    /// The strokes' share of `extent`: each point's centreline, and the band
    /// the pen lays around it.
    private static func addStrokes(
        of page: RMPage, geometry: TextGeometry?, pageSize: CGSize, edge: InkEdge, to extent: inout ContentExtent
    ) {
        for stroke in strokes(of: page, geometry: geometry) {
            // The eraser is not drawn, and it has no business widening the
            // sheet.
            if stroke.tool?.isEraser == true { continue }

            for point in stroke.points {
                let location = convert(point, pageSize: pageSize)
                extent.reach(location)
                // The points are the centreline; the pen lays a band of
                // its own width around it.
                let half = edge.halfWidth(at: point)
                extent.bounds = extent.bounds.union(
                    CGRect(
                        x: location.x - half,
                        y: location.y - half,
                        width: half * 2,
                        height: half * 2
                    )
                )
            }
        }
    }

    /// The images' share of `extent`. An image widens the sheet the way ink
    /// does: a capture placed past the edge would otherwise be clipped off
    /// silently.
    private static func addImages(
        of page: RMPage, geometry: TextGeometry?, pageSize: CGSize, to extent: inout ContentExtent
    ) {
        for image in images(of: page, geometry: geometry) {
            for vertex in image.vertices {
                let corner = convert(x: vertex.x, y: vertex.y, pageSize: pageSize)
                extent.bounds = extent.bounds.union(CGRect(origin: corner, size: .zero))
                // Counted as a centreline as well, and not only into `bounds`:
                // the edge rules below cut whatever hangs over an edge that the
                // ink itself did not cross, and an image is not a band around
                // a line — its corner is where it ends. Left out, a capture
                // placed past the edge would be trimmed away by a rule meant
                // for the ribbon of a pen.
                extent.reach(corner)
            }
        }
    }

    /// The typed text's share of `extent`. Typed text can run past the
    /// bottom of the page just as handwriting can, and a page of nothing but
    /// text would otherwise take its bounds from its strokes alone — of
    /// which there are none.
    private static func addText(
        of page: RMPage,
        geometry: TextGeometry?,
        pageSize: CGSize,
        sheet: CGRect,
        edge: InkEdge,
        to extent: inout ContentExtent
    ) {
        guard let text = page.text, let geometry, let frame = geometry.frameBottom else { return }

        var bounds = extent.bounds.union(
            CGRect(origin: convert(x: text.originX, y: text.originY, pageSize: pageSize), size: .zero)
        )

        // The column counts sideways the way the pen does: a column wider
        // than the sheet takes the square sheet below, the same one ink
        // past the edge takes. Inferred from one page and its export: on a
        // Move in automatic reflow, a 936 column laid from −370 on an 820
        // canvas exports the page 1458 wide, the column's origin 359 units in from the left — the
        // square, centred. Other layouts that overflow are untested. A
        // column inside the sheet changes nothing here.
        if let width = text.columnWidth {
            let left = convert(x: text.originX, y: text.originY, pageSize: pageSize).x
            let right = convert(x: text.originX + width, y: text.originY, pageSize: pageSize).x
            extent.leftmost = min(extent.leftmost ?? left, left)
            extent.rightmost = max(extent.rightmost ?? right, right)
        }

        let bottom = convert(x: text.originX, y: frame, pageSize: pageSize).y

        // The sheet follows the text's frame the way it follows the ink:
        // only once the frame is past the edge by more than the foot, and
        // then to the frame plus the foot. A frame three units over the
        // edge leaves the exported sheet as it is; frames further over
        // come back exactly a foot below themselves.
        switch edge {
        case .ribbon:
            let floor = bottom < sheet.minY - InkEdge.textFoot ? bottom - InkEdge.textFoot : sheet.minY
            extent.textFloor = floor
            bounds = bounds.union(CGRect(x: bounds.minX, y: floor, width: 0, height: 0))
        case .uncut:
            // The same foot, with no threshold: a frame past the edge by
            // any amount carries the sheet.
            if bottom < sheet.minY {
                bounds = bounds.union(CGRect(x: bounds.minX, y: bottom - InkEdge.textFoot, width: 0, height: 0))
            }
        case .centreline:
            bounds = bounds.union(CGRect(x: bounds.minX, y: bottom, width: 0, height: 0))
        }

        extent.bounds = bounds
    }

    /// The sideways rule, which answers whether it squared the sheet.
    private static func squareSideways(
        _ extent: inout ContentExtent, pageSize: CGSize, sheet: CGRect, edge: InkEdge
    ) -> Bool {
        // Sideways there is no foot at all, and no following the ink either:
        // the sheet becomes the square — side = the canvas height — and stops
        // there, whatever the pen did. For example, on a notebook drawn for it,
        // one page whose ink stopped short of the edge at ±987 and one whose
        // ink ran out to +1559 both came back exactly 2160 wide, the second
        // with its far ink simply cut off. So this sets the width rather than
        // widening to it.
        guard edge.hugsTheRibbon, let leftmost = extent.leftmost, let rightmost = extent.rightmost,
            leftmost < sheet.minX || rightmost > sheet.maxX
        else { return false }

        let square = max(pageSize.width, pageSize.height)
        extent.bounds.origin.x = (pageSize.width - square) / 2
        extent.bounds.size.width = square
        return true
    }

    /// The foot of blank a sheet carried downwards keeps below the ink.
    private static func addFoot(_ extent: inout ContentExtent, sheet: CGRect, edge: InkEdge) {
        // A sheet carried downwards by the ink keeps a foot of blank below the
        // last point, matching exported PDFs; without it the sheet
        // would end flush against the ribbon instead.
        //
        // `minY`, not `maxY`: here the axis runs upwards, so the sheet carried
        // downwards is the one whose bottom has gone below the page's — the
        // same edge the `.centreline` block below extends by its margin.
        // Whether it grows is decided by the centreline; how far, by the
        // ribbon. Both halves hold against exported PDFs: a stroke
        // ending on the last unit of the page hangs half a band over the
        // edge and does not grow the sheet at all, while a sheet that does
        // grow clears the drawn band — not its centre — by the foot.
        // And it has to be past the edge by more than the foot itself before
        // anything happens: for example, on four pages drawn to order, ink 40
        // units below the page left the sheet exactly as it was, while 80,
        // 160 and 240 all grew to the ink plus the foot. The two live
        // readings fall on the same side of that line — 32 did not grow, 270
        // did.
        //
        // Which reads as the export keeping a foot of clearance rather than
        // adding one: while the ink is nearer the bottom than that, the page
        // already provides it, and only ink that would eat into the clearance
        // moves the edge.
        //
        // Ink near enough to the edge that the sheet does not move is cut,
        // not accommodated. Without that the overhanging half-band would grow
        // the page by its own width: a stroke 40 units below would come out
        // 34 units too tall where the export gives the plain sheet. The typed
        // text keeps the edge it asked for either way: strokes close to the
        // sheet do not cut off text that runs past it. On a Move, a page of
        // strokes inside the sheet and text to 1872.75 units exports to that
        // depth.
        if case .ribbon = edge, let deepest = extent.deepest {
            let inkFloor = extent.inkFloor ?? extent.bounds.minY
            let carried = deepest < sheet.minY - InkEdge.foot ? inkFloor - InkEdge.foot : sheet.minY
            let floor = min(carried, extent.textFloor ?? sheet.minY)
            let top = extent.bounds.maxY
            extent.bounds.origin.y = floor
            extent.bounds.size.height = top - floor
        }

        // Uncut: the ribbon already reaches wherever the pen went; a sheet
        // the pen carried past the edge keeps the same foot of clearance
        // under it, whatever the distance.
        if case .uncut = edge, let deepest = extent.deepest, deepest < sheet.minY {
            extent.bounds.origin.y -= InkEdge.foot
            extent.bounds.size.height += InkEdge.foot
        }
    }

    /// The overhang cut from the other three edges.
    private static func cutOverhang(_ extent: inout ContentExtent, sheet: CGRect, edge: InkEdge, squared: Bool) {
        // The other three edges follow the rule the bottom one follows: ink
        // whose centreline stayed on the page cannot carry the sheet past it,
        // so the half-band hanging over is cut rather than accommodated.
        //
        // For example, with a frame drawn along the page's own edges
        // (`Fixture 28`, exported from a Move): the export gives the plain
        // sheet, 820 units wide, where an uncut ribbon would give 823 — half
        // a stroke over each edge the frame stands on. The same three units
        // show on the turned page and on the corner squares of `Fixture 30`,
        // and on the page where the frame stands 47 units inside the edge
        // both sides agree, which is what says the difference is the
        // overhang and not the sheet.
        //
        // Not sideways once the sheet is the square: the pen crossed one
        // side, and the square's margin on the other side is the window's
        // own, not an overhang. Cutting it there would give a page written
        // past its right edge a sheet 1139 wide with the canvas pressed to
        // the left, where exported PDFs show the same page centred on the
        // square, 1458 wide. The top has a rule of its own, below.
        if case .ribbon = edge {
            if !squared, let leftmost = extent.leftmost, leftmost >= sheet.minX, extent.bounds.minX < sheet.minX {
                extent.bounds.size.width -= sheet.minX - extent.bounds.minX
                extent.bounds.origin.x = sheet.minX
            }

            if !squared, let rightmost = extent.rightmost, rightmost <= sheet.maxX, extent.bounds.maxX > sheet.maxX {
                extent.bounds.size.width -= extent.bounds.maxX - sheet.maxX
            }

            // The top mirrors the bottom: ink above it by more than the foot
            // keeps the foot above its band, and nearer the top its overhang
            // is cut. On exports, strokes 26 units above the top end flush
            // against it, and a stroke 403 units above grows the sheet by 453.
            if let highest = extent.highest, highest > sheet.maxY + InkEdge.foot {
                extent.bounds.size.height += InkEdge.foot
            } else if extent.bounds.maxY > sheet.maxY {
                extent.bounds.size.height -= extent.bounds.maxY - sheet.maxY
            }
        }
    }

    /// The `.centreline` margin, added along the edges that grew.
    private static func addMargin(_ extent: inout ContentExtent, sheet: CGRect, edge: InkEdge) {
        // The margin is added only along the edges that grew — see `InkEdge`.
        if case .centreline(let margin) = edge {
            if extent.bounds.minX < sheet.minX {
                extent.bounds.origin.x -= margin
                extent.bounds.size.width += margin
            }

            if extent.bounds.maxX > sheet.maxX { extent.bounds.size.width += margin }

            if extent.bounds.minY < sheet.minY {
                extent.bounds.origin.y -= margin
                extent.bounds.size.height += margin
            }

            if extent.bounds.maxY > sheet.maxY { extent.bounds.size.height += margin }
        }
    }

    /// How the edge of the ink is determined when the sheet has to grow.
    ///
    /// Two cases, checked separately against exported PDFs, and
    /// they disagree — hence a choice rather than a constant. A notebook
    /// sheet hugs the drawn ribbon (the stroke width and nothing more); an
    /// annotated PDF grows from the centreline of the points plus a margin.
    enum InkEdge: Sendable {
        /// The blank an export leaves below the last point on a sheet the ink
        /// has carried downwards.
        ///
        /// For example, on an exported seven-page notebook: two pages ran past the bottom, their lowest points at 3818.1
        /// and 4167.2, and the pages came out 3865 and 4215 units tall — 46.9
        /// and 47.8 below the ink. The two disagree by less than the rounding
        /// of the boxes they were read from, which state whole points; one
        /// constant of 47 covers both.
        static let foot: Double = 47

        /// The blank an export leaves under the frame of typed text on a
        /// sheet the text has carried downwards — under the last baseline,
        /// its line's descent and the 24 every paragraph keeps below itself.
        ///
        /// For example, across the eighteen grown pages of the text corpus
        /// (`Fixture 01`…`05` and `10`, exported from a Move): a page ending
        /// in a Latin body line was 64.8…67.1 below its last baseline, in
        /// an Arabic one 79.7, in a heading 67.1…69.0, in a subheading
        /// 58.8…63.8 — each the descent of that line plus 24 plus this, to
        /// within the whole points the page boxes are stated in.
        static let textFoot: Double = 25

        /// The edge of the drawn ribbon and nothing more, trimmed where
        /// exported PDFs trim: ink hanging a little over an edge
        /// is cut, not accommodated.
        case ribbon
        /// The centreline of the points plus a margin along a grown edge.
        case centreline(margin: Double)
        /// The edge of the drawn ribbon, and nothing ever cut: every band
        /// the pen laid is on the sheet, for a bitmap an engine reads or a
        /// person looks at.
        case uncut

        /// How far a point extends to each side.
        func halfWidth(at point: StrokePoint) -> Double {
            switch self {
            case .ribbon, .uncut: point.lineWidth / 2
            case .centreline: 0
            }
        }

        /// Whether the sheet is measured by the ribbon — and so widens to
        /// the square when the pen left the page sideways.
        var hugsTheRibbon: Bool {
            switch self {
            case .ribbon, .uncut: true
            case .centreline: false
            }
        }
    }
}
