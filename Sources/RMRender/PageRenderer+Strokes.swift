// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import CoreGraphics
import CoreText
import Foundation
import RMLines
import RMMarks

/// Strokes and highlights: which are drawn by CoreGraphics and which are
/// written as ink, and the paint, outline and box of each.
extension PageRenderer {
    /// The ink of `page` written apart, and where it begins: the strokes
    /// from `inkSplit(of:images:)` on, written under the transform the page
    /// is drawn under — `place` applied to a fresh context, the way the
    /// drawing applies it to its own, so that the transform is CoreGraphics'
    /// to the bit — and before them the highlights, where
    /// `writesHighlights(of:split:images:)` says they can go with them. A
    /// page whose transform the writer does not take
    /// (`InkStream.init(transform:)`) is CoreGraphics' whole: its split is
    /// its count of strokes, and it has no ink.
    ///
    /// Highlights with no stroke written after them are written only where
    /// `highlightsAlone` says that pays: where it spares CoreGraphics the
    /// page (an overlay's native share, `AnnotatedPDFRenderer.coreGraphicsPaints`).
    /// Where CoreGraphics draws the page anyway, a few rectangles cost it
    /// nothing, and ink of their own would put the page into the update
    /// (`InkUpdate`) for them alone — a redrawn book of highlights came out
    /// 7% larger and no faster.
    ///
    /// `box` is the media box of the page CoreGraphics draws the rest on:
    /// the box a transparency layer is clipped to. Where it is given, the
    /// layers are written with the ink (`InkStream.beginGroup`); where it is
    /// not, they are CoreGraphics', and the ink begins after the last of
    /// them.
    static func writtenInk(
        of page: RMPage, pageSize: CGSize, geometry: TextGeometry?, highlightsAlone: Bool = false,
        box: CGRect? = nil, place: (CGContext) -> Void
    ) -> (split: Int, highlights: Bool, ink: PreparedInk?) {
        let placed = strokes(of: page, geometry: geometry)
        let pictures = images(of: page, geometry: geometry)
        let split = inkSplit(of: placed, images: pictures, groups: InkStream.layerBox(box) != nil)
        let highlights =
            (highlightsAlone || split < placed.count)
            && writesHighlights(of: page, split: split, images: pictures)

        guard split < placed.count || highlights,
            let transform = contextTransform(place),
            let stream = InkStream(transform: transform, box: box)
        else { return (placed.count, false, nil) }

        if highlights { writeHighlights(of: page, into: stream, pageSize: pageSize) }

        writeInk(page, into: stream, pageSize: pageSize, geometry: geometry, from: split)

        // Ink that could not be deflated is CoreGraphics' again, all of it.
        guard let ink = PreparedInk(stream) else {
            return stream.isEmpty ? (split, highlights, nil) : (placed.count, false, nil)
        }

        return (split, highlights, ink)
    }

    /// Whether a page's highlights can be written with its ink rather than
    /// drawn by CoreGraphics: where nothing CoreGraphics draws comes after
    /// them — no stroke before `split`, no picture — so that the written
    /// bands land on what they would have landed on, the template and the
    /// typed text, and under every stroke. A band multiplies what is under
    /// it, and what is under it is the same either way: CoreGraphics' share
    /// of the page, then the bands, then the strokes.
    ///
    /// A rectangle that is not finite keeps them all CoreGraphics': it is
    /// what CoreGraphics makes of one, not this.
    static func writesHighlights(of page: RMPage, split: Int, images placedImages: [PageImage]) -> Bool {
        split == 0 && placedImages.isEmpty && !page.highlights.isEmpty
            && page.highlights.allSatisfy { highlight in
                highlight.rectangles.allSatisfy { rectangle in
                    [rectangle.minX, rectangle.minY, rectangle.width, rectangle.height].allSatisfy(\.isFinite)
                }
            }
    }

    /// A page's highlights written into `stream`: the part of `draw` that
    /// `draw(…writtenHighlights:)` leaves out, painting what it would have
    /// painted.
    static func writeHighlights(of page: RMPage, into stream: InkStream, pageSize: CGSize) {
        for highlight in page.highlights {
            let rgb = highlight.rgb

            for rectangle in highlight.rectangles {
                stream.highlight(
                    band(rectangle, pageSize: pageSize), red: rgb.red, green: rgb.green, blue: rgb.blue
                )
            }
        }
    }

    /// A highlight's rectangle on the page: it arrives in the page's
    /// coordinates, counted from the top; the context counts from the
    /// bottom.
    static func band(_ rectangle: CGRect, pageSize: CGSize) -> CGRect {
        let topLeft = convert(x: rectangle.minX, y: rectangle.minY, pageSize: pageSize)
        return CGRect(x: topLeft.x, y: topLeft.y - rectangle.height, width: rectangle.width, height: rectangle.height)
    }

    /// The bands of a page's erasers, each with its place in the sequence.
    ///
    /// What the erasers take off, cut out of the ink rather than painted
    /// over it.
    ///
    /// Painting is what a blend mode would do, and there is no blend mode
    /// for it here: `destinationOut` is not one of the modes a PDF carries,
    /// and CoreGraphics drops it without a word, so the page would come
    /// out unchanged. White paint is no answer either, because the
    /// eraser leaves the template alone and white would cover it. So the
    /// ink is cut: the band an eraser laid down is subtracted from the
    /// outline of every stroke drawn **before** it, and a stroke drawn
    /// after is untouched, exactly as on the tablet.
    ///
    /// Tools 6 and 22 erase earlier ink. The area eraser is tool 8 and takes nothing off — its
    /// page in a Move export of `Fixture 13` came back whole where the
    /// other came back with half the ink gone.
    static func erasers(of placed: [Stroke], pageSize: CGSize) -> [(position: Int, band: CGPath)] {
        placed.enumerated().compactMap { position, stroke in

            guard stroke.tool?.cutsEarlierInk == true else { return nil }

            if stroke.tool != .eraser, stroke.points.count == 1, let point = stroke.points.first {
                let center = convert(point, pageSize: pageSize)
                let diameter = CGFloat(point.lineWidth)
                let rect = CGRect(
                    x: center.x - diameter / 2, y: center.y - diameter / 2,
                    width: diameter, height: diameter)
                return (position, CGPath(ellipseIn: rect, transform: nil))
            }

            guard stroke.points.count > 1 else { return nil }

            return (position, outline(of: stroke, pageSize: pageSize))
        }
    }

    /// What the stroke at `position` paints, less whatever the erasers after
    /// it took off.
    static func paint(
        of stroke: Stroke,
        at position: Int,
        pageSize: CGSize,
        erasers: [(position: Int, band: CGPath)],
        inSharedLayer: Bool
    ) -> StrokePaint? {
        // Only the erasers that could have reached this stroke. A page with
        // an eraser in one corner should draw the other corner exactly as a
        // page without one: cutting is a different path through the drawing
        // — a stroked tool has to become a filled outline to have anything
        // to cut — and a stroke nobody erased must not take it.
        let reach = erasers.isEmpty ? .null : coveredBox(of: stroke, pageSize: pageSize)
        return paint(
            of: stroke,
            pageSize: pageSize,
            erasedBy:
                erasers
                .filter { $0.position > position && $0.band.boundingBox.intersects(reach) }
                .map(\.band),
            inSharedLayer: inSharedLayer
        )
    }

    /// Where a page's ink can be written apart from CoreGraphics' drawing:
    /// the position of the first stroke after the last thing only
    /// CoreGraphics draws — a picture, or, where the writer takes no
    /// transparency layer (`groups` off), a stroke in a shared layer. The
    /// strokes from there on come after everything else on the page, so
    /// they can be written after it (`writeInk`) and the page paints the
    /// same. The page's count when nothing can be.
    ///
    /// A picture closes the shared layer open before it (`draw`), so the
    /// strokes after it start no layer CoreGraphics began.
    static func inkSplit(of placed: [Stroke], images placedImages: [PageImage], groups: Bool = false) -> Int {
        var split = 0

        for image in placedImages {
            // Drawn before the stroke at `strokesBefore`, or after them all.
            split = max(split, min(max(image.strokesBefore, 0), placed.count))
        }

        if !groups {
            for (position, stroke) in placed.enumerated() where sharedLayerKey(of: stroke) != nil {
                split = max(split, position + 1)
            }
        }

        return split
    }

    /// The strokes of a page from `split` on, written into `stream` — the
    /// part of `draw` that `draw(…inkSplit:)` leaves out, painting what it
    /// would have painted. `geometry` is the page's typed text laid out, as
    /// `draw` is handed it.
    static func writeInk(
        _ page: RMPage,
        into stream: InkStream,
        pageSize: CGSize,
        geometry: TextGeometry?,
        from split: Int
    ) {
        let placed = strokes(of: page, geometry: geometry)

        guard split < placed.count else { return }

        let erasers = erasers(of: placed, pageSize: pageSize)
        // The shared layers as `draw` opens and closes them, written as the
        // transparency groups CoreGraphics makes of them.
        var sharedLayer: SceneItemID?

        for (position, stroke) in placed.enumerated().dropFirst(split) {
            let layer = stream.takesGroups ? sharedLayerKey(of: stroke) : nil

            if layer != sharedLayer {
                if sharedLayer != nil { stream.endGroup() }

                if layer != nil { stream.beginGroup(alpha: stroke.alpha, darkens: true) }

                sharedLayer = layer
            }

            paint(of: stroke, at: position, pageSize: pageSize, erasers: erasers, inSharedLayer: layer != nil)?
                .write(into: stream)
        }

        if sharedLayer != nil { stream.endGroup() }
    }

    /// Which shared layer a stroke goes into, or `nil` when it is drawn on its
    /// own: a shader stroke the eraser cut, one layer per source it was cut
    /// from.
    static func sharedLayerKey(of stroke: Stroke) -> SceneItemID? {
        guard stroke.tool == .shader, stroke.points.count > 1 else { return nil }

        return stroke.sourceId
    }

    /// The rectangle a stroke's ink can touch: its points, spread by the widest
    /// band it carries — and, for a square end, by the reach of its corner,
    /// which a diagonal stroke carries √2 of the half width along each axis;
    /// for a mitred join, by the longest mitre the limit lets through.
    private static func coveredBox(of stroke: Stroke, pageSize: CGSize) -> CGRect {
        let widest = stroke.points.map(\.width).max() ?? 0
        let square: CGFloat = stroke.end == .square ? 2.squareRoot() : 1
        let mitre: CGFloat = stroke.tool?.lineJoin == .miter ? CGFloat(PenTool.lineMiterLimit) : 1
        let corner = max(square, mitre)
        let half = CGFloat(Double(widest) / InkScale.unitsPerRawWidth) / 2 * corner + 1
        var box = CGRect.null

        for point in stroke.points {
            let location = convert(point, pageSize: pageSize)
            box = box.union(
                CGRect(x: location.x - half, y: location.y - half, width: half * 2, height: half * 2)
            )
        }

        return box
    }

    /// The band a stroke lays on the page, as a path in page coordinates.
    private static func outline(of stroke: Stroke, pageSize: CGSize) -> CGPath {
        let path = CGMutablePath()

        for element in StrokeOutline.elements(of: stroke) {
            switch element {
            case .move(let point):
                path.move(to: convert(point, pageSize: pageSize))
            case .line(let point):
                path.addLine(to: convert(point, pageSize: pageSize))
            case .curve(let control1, let control2, let to):
                path.addCurve(
                    to: convert(to, pageSize: pageSize),
                    control1: convert(control1, pageSize: pageSize),
                    control2: convert(control2, pageSize: pageSize)
                )
            case .close:
                path.closeSubpath()
            }
        }

        return path
    }

    /// The same for a stroke drawn as a line rather than as a contour: the
    /// line turned into the shape it covers, so that something can be cut out
    /// of it.
    private static func strokedOutline(of stroke: Stroke, pageSize: CGSize) -> CGPath {
        let line = CGMutablePath()

        for (index, point) in stroke.points.enumerated() {
            let location = convert(point, pageSize: pageSize)

            if index == 0 { line.move(to: location) } else { line.addLine(to: location) }
        }

        // The cap and the join are the tool's, as the stroked branch draws
        // them: the erased
        // stroke has to differ from the untouched one in the hole and in
        // nothing else.
        return line.copy(
            strokingWithWidth: stroke.lineWidth, lineCap: stroke.end.lineCap,
            lineJoin: stroke.tool?.lineJoin ?? .round, miterLimit: CGFloat(PenTool.lineMiterLimit)
        )
    }

    /// What one stroke paints, worked out once and painted by either of the
    /// two that paint a page's ink: CoreGraphics (`draw(in:masks:)`), or the
    /// writer that writes it in CoreGraphics' place (`write(into:)`). The
    /// decisions — which shape, which colour, cut by which erasers — are
    /// made here, so the two cannot come to paint different things.
    struct StrokePaint {
        /// What a stroke is painted as.
        enum Shape {
            /// A contour filled, nonzero.
            case fill(CGPath)
            /// A pencil: the contour is the clip, the mask decides which units
            /// inside it are graphite and which are paper, laid over
            /// `rectangle`.
            case mask(clip: CGPath, bits: StrokeGrainMask.Bits, rectangle: CGRect)
            /// A stroked line through the points.
            case line(points: [CGPoint], width: Double, cap: CGLineCap, join: CGLineJoin)
        }

        /// What is painted.
        let shape: Shape
        /// The red component of the colour.
        let red: Double
        /// The green component of the colour.
        let green: Double
        /// The blue component of the colour.
        let blue: Double
        /// The alpha of the paint.
        let alpha: Double
        /// Whether the paint darkens what is under it.
        let darkens: Bool
        /// Inside a shared layer the blend and the alpha are the layer's, put
        /// on once when it is composited; a stroke drawn there is opaque.
        let inSharedLayer: Bool

        /// The stroke painted by CoreGraphics, call for call as it always
        /// was. `masks` is the document's record of grain masks where part
        /// of its ink is written apart (`InkMaskLedger`).
        func draw(in context: CGContext, masks: InkMaskLedger? = nil) {
            context.saveGState()

            // Darken rather than an alpha, for the highlighter and the shader:
            // that is what exported PDFs declare, and it is what leaves
            // the text under the band alone instead of washing it out.
            if !inSharedLayer {
                if darkens { context.setBlendMode(.darken) }

                context.setAlpha(alpha)
            }

            switch shape {
            case .fill(let path):
                context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
                context.addPath(path)
                context.fillPath(using: .winding)
            case .mask(let clip, _, _) where clip.isEmpty:
                // A contour of nothing: nothing to paint. Clipping to it
                // would clip nothing away and draw the whole mask.
                break
            case .mask(let clip, let bits, let rectangle):
                context.setFillColor(red: red, green: green, blue: blue, alpha: 1)

                if let mask = StrokeGrainMask.image(of: masks?.drawn(bits) ?? bits) {
                    // Nothing is interpolated: a texel is a unit of the page,
                    // and a blurred texel is a grey that an export never
                    // draws.
                    context.addPath(clip)
                    context.clip()
                    context.interpolationQuality = .none
                    context.draw(mask, in: rectangle)
                } else {
                    context.addPath(clip)
                    context.fillPath(using: .winding)
                }
            case .line(let points, let width, let cap, let join):
                context.setStrokeColor(red: red, green: green, blue: blue, alpha: 1)
                context.setLineWidth(width)
                context.setLineCap(cap)
                context.setLineJoin(join)
                context.setMiterLimit(CGFloat(PenTool.lineMiterLimit))
                context.beginPath()

                for (index, point) in points.enumerated() {
                    if index == 0 {
                        context.move(to: point)
                    } else {
                        context.addLine(to: point)
                    }
                }

                context.strokePath()
            }

            context.restoreGState()
        }

        /// The stroke written in CoreGraphics' place, painting what `draw`
        /// paints. Inside a shared layer — a group the writer has open
        /// (`InkStream.beginGroup`) — opaque and unblended, as `draw` leaves
        /// it there.
        func write(into stream: InkStream) {
            let alpha = inSharedLayer ? 1 : alpha
            let darkens = inSharedLayer ? false : darkens

            switch shape {
            case .fill(let path):
                stream.fill(path, red: red, green: green, blue: blue, alpha: alpha, darkens: darkens)
            case .mask(let clip, let bits, let rectangle):
                stream.mask(
                    bits, in: rectangle, clip: clip, red: red, green: green, blue: blue, alpha: alpha, darkens: darkens
                )
            case .line(let points, let width, let cap, let join):
                stream.stroke(
                    points, width: width, cap: cap, join: join, miterLimit: PenTool.lineMiterLimit,
                    red: red, green: green, blue: blue, alpha: alpha, darkens: darkens
                )
            }
        }
    }

    /// What one stroke paints, exactly as the loop above draws it in place,
    /// less whatever the erasers drawn after it took off; `nil` where it
    /// paints nothing.
    static func paint(
        of stroke: Stroke,
        pageSize: CGSize,
        erasedBy erasers: [CGPath],
        inSharedLayer: Bool
    ) -> StrokePaint? {
        guard stroke.points.count > 1 else { return nil }

        // Do not paint the eraser: its stroke looks like ink, and drawing it
        // would cover the page where the user was rubbing out. The taking-off
        // is in `draw`, by subtracting this band from strokes laid down
        // before it. For example, on a Move export of `Fixture 13`, the page
        // with a band crossed by an eraser came back with half our ink, and the
        // half missing is exactly the band under the eraser. The area eraser
        // (tool 8) is the other way about: its page came back whole, so it
        // takes nothing off.
        //
        // Taken off rather than painted over: white would cover the template
        // too, and the eraser leaves the template alone.
        if stroke.tool?.isEraser == true { return nil }

        let rgb = stroke.rgb
        /// The stroke's colour and blend put on `shape`.
        func painted(_ shape: StrokePaint.Shape) -> StrokePaint {
            StrokePaint(
                shape: shape, red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: stroke.alpha,
                darkens: stroke.blend.darkens, inSharedLayer: inSharedLayer
            )
        }

        if !stroke.isStroked || !erasers.isEmpty {
            // A filled contour, the way an export draws seven tools of
            // nine. One fill for the whole stroke, or a translucent tool
            // would darken at every overlap of its own pieces.
            //
            // The two stroked tools come through here as well when
            // something erased them: a line has no shape to cut a hole in, so
            // it is turned into the band it covers first.
            var shape =
                stroke.isStroked
                ? strokedOutline(of: stroke, pageSize: pageSize)
                : outline(of: stroke, pageSize: pageSize)

            for eraser in erasers { shape = shape.subtracting(eraser) }

            // Erased entirely — or a contour of nothing to begin with: the
            // stroke paints nothing. It must not go on as a clip: CoreGraphics
            // clips to nothing only where there is a path, and a pencil
            // stroke an eraser took away whole came out as the full rectangle
            // of its grain. A contour of no area still has its elements, and
            // clips to nothing as it should, so only a path of none is left
            // out here.
            if shape.isEmpty { return nil }

            let grain = stroke.grain

            if grain != .solid,
                let box = StrokeGrainMask.box(of: stroke),
                let bits = StrokeGrainMask.bits(for: stroke, grain: grain, in: box)
            {
                // The pencils: the contour still decides the edge — it is the
                // clip — and the mask decides which units inside it are
                // graphite and which are paper.
                let corner = convert(x: box.minX, y: box.maxY, pageSize: pageSize)
                return painted(
                    .mask(
                        clip: shape,
                        bits: bits,
                        rectangle: CGRect(x: corner.x, y: corner.y, width: box.width, height: box.height)
                    ))
            }

            return painted(.fill(shape))
        }

        // A stroked line: what an export does with the fineliner and
        // the highlighter, and cheaper than a contour for the same picture.
        return painted(
            .line(
                points: stroke.points.map { convert($0, pageSize: pageSize) },
                width: stroke.lineWidth,
                cap: stroke.end.lineCap,
                join: stroke.tool?.lineJoin ?? .round
            ))
    }

    /// The page's strokes in the sheet's own coordinates.
    ///
    /// Handwriting anchored to typed text arrives from the parser counted from
    /// its paragraph, because where that paragraph lands is not known until the
    /// text has been laid out. Everything else comes through untouched.
    ///
    /// Here rather than at the call sites, so that no route to the paper can
    /// forget it: the notebook renderer and the one that draws marks onto an
    /// imported PDF both go through `draw`, and the sheet is sized by
    /// `contentBounds`, which asks the same question of the same geometry.
    static func strokes(of page: RMPage, geometry: TextGeometry?) -> [Stroke] {
        // Drawn widths before placing: what is measured against the export
        // is the ink as the export has it, and the bounds of the sheet are
        // read off the same strokes that are drawn.
        let drawn = page.strokes.map(\.drawn)

        guard let geometry else { return drawn }

        return geometry.placing(drawn)
    }

    /// The same strokes, for measuring rather than for drawing.
    ///
    /// Public on purpose: where anchored handwriting lands is a matter of
    /// the layout, and the only way to check it against an exported PDF
    /// is to ask the renderer itself. Reading the coordinates out of
    /// `RMPage.strokes` instead answers with the file's own, which for anchored
    /// handwriting is not where it goes.
    public static func placedStrokes(of page: RMPage, pageSize: CGSize = defaultPageSize) -> [Stroke] {
        strokes(of: page, geometry: page.text.map { TextGeometry($0, pageSize: pageSize) })
    }
}
