// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import CoreGraphics
import CoreText
import Foundation
import RMLines
import RMMarks

/// Typed text: its lines and widths, list markers and checkboxes, and the
/// drawing of a laid-out text block.
extension PageRenderer {
    /// The marker in front of an item of a list.
    ///
    /// Which of the three ways it is drawn is the family's business, and each
    /// way has its own place on the line: a bullet is a glyph set from the
    /// left, a number is a glyph set to end just before the text, a checkbox
    /// is a drawn box. The gaps are `TypeMetrics` constants that match
    /// exported PDFs.
    private static func drawListMarker(
        _ paragraph: TextGeometry.Paragraph,
        left: Double,
        in context: CGContext,
        pageSize: CGSize
    ) {
        guard let style = paragraph.format?.style, let family = style.listFamily else { return }

        let text = left + paragraph.indent
        let attributes = TextGeometry.attributes(size: paragraph.size, face: paragraph.face)

        /// Sets `label` in the paragraph's face, starting at `start` when it
        /// is given and otherwise ending at `right`.
        func draw(_ label: String, endingAt right: Double?, startingAt start: Double?) {
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: label, attributes: attributes)
            )
            let x = start ?? (right ?? 0) - CTLineGetTypographicBounds(line, nil, nil, nil)
            context.textPosition = convert(x: x, y: paragraph.baseline, pageSize: pageSize)
            CTLineDraw(line, context)
        }

        switch family {
        case .bullet:
            // A glyph and not a drawn shape, and a different one at every level:
            // `•`, then `◦`, then `–`.
            draw(
                ListMarker.bullet(level: paragraph.level),
                endingAt: nil,
                startingAt: text - TypeMetrics.bulletGap
            )
        case .numbered:
            // Ending just before the text, which is where an export ends it:
            // items at 286 carry numbers ending at 264.5, items at 334 at 312.5.
            draw(
                ListMarker.label(ordinal: paragraph.ordinal, level: paragraph.level),
                endingAt: text - TypeMetrics.markerGap,
                startingAt: nil
            )
        case .checkbox:
            drawCheckbox(
                state: paragraph.checkbox ?? .unticked,
                at: convert(
                    x: text - TypeMetrics.checkboxGap,
                    y: paragraph.baseline,
                    pageSize: pageSize
                ),
                in: context
            )
        }
    }

    /// A checkbox, drawn as a path rather than typed as a glyph: `☐` and `☑`
    /// are missing from the fallback faces. A ticked box is filled with a
    /// white tick inside, as in exported PDFs; the box hangs
    /// `checkboxDrop` below the baseline rather than standing wholly above it.
    private static func drawCheckbox(state: CheckboxState, at baseline: CGPoint, in context: CGContext) {
        let side = TypeMetrics.checkboxSide
        // The context counts y upwards, so dipping below the baseline is a
        // subtraction here and an addition on the page.
        let box = CGRect(
            x: baseline.x,
            y: baseline.y - TypeMetrics.checkboxDrop,
            width: side,
            height: side
        )
        context.saveGState()
        context.setLineWidth(TypeMetrics.checkboxStroke)
        context.setStrokeColor(inkColour)
        context.setFillColor(inkColour)

        switch state {
        case .ticked:
            context.fill(box)
            context.setStrokeColor(paperColour)
            context.beginPath()

            for (position, point) in Calibration.checkboxTick.enumerated() {
                let corner = CGPoint(x: box.minX + side * point.x, y: box.minY + side * point.y)

                if position == 0 { context.move(to: corner) } else { context.addLine(to: corner) }
            }

            context.strokePath()
        case .partial:
            // Some of the nested items ticked and some not: an export draws
            // the empty box with a dash across its middle.
            context.stroke(box)
            let inset = side * Calibration.checkboxDashInset
            context.beginPath()
            context.move(to: CGPoint(x: box.minX + inset, y: box.midY))
            context.addLine(to: CGPoint(x: box.maxX - inset, y: box.midY))
            context.strokePath()
        case .unticked:
            context.stroke(box)
        }

        context.restoreGState()
    }

    /// The tick inside a filled checkbox is the paper showing through.
    private static let paperColour = CGColor(red: 1, green: 1, blue: 1, alpha: 1)

    /// What a numbered item is called at its level of nesting.
    ///
    /// The format numbers three levels three ways — `1. 2.`, then `a. b.`,
    /// then `i. ii.` — and each level counts on its own, so the item after a
    /// nested block continues the level it belongs to.
    enum ListMarker {
        /// Which glyph at which level — `Calibration.listBullet`.
        static func bullet(level: Int) -> String { Calibration.listBullet(level: level) }

        /// The numbering scheme comes from `Calibration`; the spelling of the
        /// label is decided here.
        static func label(ordinal: Int, level: Int) -> String {
            switch Calibration.listNumbering(level: level) {
            case .decimal: "\(ordinal)."
            case .letter: "\(letter(ordinal))."
            case .roman: "\(roman(ordinal))."
            }
        }

        /// `a … z`, then `aa`, `ab` — the spreadsheet's way, which is what a
        /// list of more than twenty-six items needs.
        private static func letter(_ ordinal: Int) -> String {
            var value = max(ordinal, 1)
            var text = ""

            while value > 0 {
                let index = (value - 1) % 26
                text = String(UnicodeScalar(UInt8(97 + index))) + text
                value = (value - 1) / 26
            }

            return text
        }

        /// The lowercase Roman numeral of `ordinal`.
        private static func roman(_ ordinal: Int) -> String {
            let table: [(Int, String)] = [
                (1000, "m"), (900, "cm"), (500, "d"), (400, "cd"),
                (100, "c"), (90, "xc"), (50, "l"), (40, "xl"),
                (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i"),
            ]
            var value = max(ordinal, 1)
            var text = ""

            for (number, sign) in table {
                while value >= number {
                    text += sign
                    value -= number
                }
            }

            return text
        }
    }

    /// The width our own faces give a string.
    ///
    /// Public for the calibration: an exported PDF states the advance
    /// of every glyph it sets, and the only way to tell how far our substitutes
    /// are from those is to measure the same string with both.
    public static func textWidth(
        _ string: String,
        size: Double,
        face: TypeFace,
        bold: Bool = false,
        italic: Bool = false,
        lessRightmostGlyph: Bool = false
    ) -> Double {
        // Built through the same attribute assembly as the layout, so the
        // measurement measures the very font the text is later set in.
        let attributed = NSMutableAttributedString(string: string)
        TextGeometry.apply(
            size: size, face: face, bold: bold, italic: italic,
            to: attributed, range: NSRange(location: 0, length: attributed.length)
        )
        let line = CTLineCreateWithAttributedString(attributed)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)

        guard lessRightmostGlyph else { return width }

        // The glyph that reaches farthest right, by where it ends rather
        // than where it starts: a mark sits past its base's origin with a
        // negative advance that steps back, and by origin alone it would
        // win. Exported PDFs state the advance **between** glyphs,
        // so the far glyph of every line leaves none — and for a line set
        // right to left that is the first glyph typed, for Devanagari the
        // last one drawn rather than the last one stored; the shaped line
        // is the one place both are the same glyph.
        var farthest = 0.0
        var advance = 0.0
        let units = Array(string.utf16)

        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)

            guard count > 0 else { continue }

            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            CTRunGetAdvances(run, CFRange(location: 0, length: count), &advances)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)

            for index in 0..<count where advances[index].width > 0 {
                // A mark never ends a line's extent in an export,
                // so it must not be the glyph taken off on ours.
                let unit = indices[index] < units.count ? units[indices[index]] : 0

                if let scalar = Unicode.Scalar(UInt32(unit)),
                    scalar.properties.generalCategory == .nonspacingMark
                {
                    continue
                }

                let end = positions[index].x + advances[index].width

                if end > farthest {
                    farthest = end
                    advance = advances[index].width
                }
            }
        }

        return width - advance
    }

    /// One visual line of typed text, in the units an exported PDF
    /// states: which paragraph it belongs to, the characters it covers, and
    /// where it sits and ends on the sheet.
    public struct TextLine: Sendable {
        /// The index of the paragraph the line belongs to.
        public let paragraph: Int
        /// The index of the first character the line covers.
        public let from: Int
        /// The index after the last character the line covers.
        public let to: Int
        /// The baseline's position on the sheet.
        public let baseline: Double
        /// Where the line starts on the sheet.
        public let start: Double
        /// Where the line ends on the sheet.
        public let end: Double
    }

    /// The typed text as it was laid out: one entry per visual line.
    ///
    /// Public for the same reason as `placedStrokes` — an exported PDF
    /// states these numbers outright, and the end of a line is where the
    /// handwriting anchored to it begins.
    public static func textLines(
        of page: RMPage,
        pageSize: CGSize = defaultPageSize
    ) -> [TextLine] {
        guard let text = page.text else { return [] }

        let geometry = TextGeometry(text, pageSize: pageSize)
        return geometry.paragraphs.flatMap { paragraph in
            paragraph.lines.compactMap { visual in

                guard let typesetter = paragraph.typesetter else { return nil }

                let line = CTTypesetterCreateLine(typesetter, visual.range)
                let start = geometry.margin(of: paragraph, line: line)
                return TextLine(
                    paragraph: paragraph.number,
                    from: visual.range.location,
                    to: visual.range.location + visual.range.length,
                    baseline: visual.baseline,
                    start: start,
                    end: start + CTLineGetTypographicBounds(line, nil, nil, nil)
                )
            }
        }
    }

    /// Draw the typed text off the layout worked out for it. All baseline
    /// arithmetic lives in `TextGeometry`; only the drawing is left here.
    ///
    /// CoreText rather than `showText`: the latter goes through single-byte
    /// encodings and cannot set Cyrillic. The text matrix is deliberately
    /// left at identity: `convert` has already moved the *position* into the
    /// context's coordinates, and the glyphs are upright in them — flipping
    /// the matrix as well would turn the text upside down.
    static func draw(_ geometry: TextGeometry, in context: CGContext, pageSize: CGSize) {
        context.saveGState()
        context.textMatrix = .identity

        for paragraph in geometry.paragraphs {
            drawListMarker(paragraph, left: geometry.left, in: context, pageSize: pageSize)

            // An empty paragraph is still a line: the three empty checkboxes
            // of a live page are exactly this. It has no typesetter and
            // nothing to draw, and it has taken its step already.
            guard let typesetter = paragraph.typesetter else { continue }

            for visual in paragraph.lines {
                let line = CTTypesetterCreateLine(typesetter, visual.range)
                let lineStart = convert(
                    x: geometry.margin(of: paragraph, line: line),
                    y: visual.baseline,
                    pageSize: pageSize
                )
                context.textPosition = lineStart
                CTLineDraw(line, context)

                if paragraph.checkbox == .ticked {
                    // A done item is struck through, as in exported PDFs. Drawn rather than asked of CoreText: an
                    // attribute would have to be applied to the string, and
                    // the string here is shared with the line breaking.
                    // From where the line began, not from where the drawing
                    // left the pen: `textPosition` has advanced to the end of
                    // the line by now, and striking from there draws a rule
                    // into the empty right margin.
                    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
                    let rule = lineStart.y + paragraph.size * Calibration.strikeHeight
                    context.saveGState()
                    context.setStrokeColor(inkColour)
                    // The floor keeps the rule visible in print, same
                    // requirement as the minimum stroke width.
                    context.setLineWidth(max(paragraph.size * Calibration.strikeWeight, 0.6))
                    context.beginPath()
                    context.move(to: CGPoint(x: lineStart.x, y: rule))
                    context.addLine(to: CGPoint(x: lineStart.x + CGFloat(width), y: rule))
                    context.strokePath()
                    context.restoreGState()
                }
            }
        }

        context.restoreGState()
    }
}
