// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import CoreGraphics
import Foundation
import RMMarks

/// A template a hand can be written along: the name a page declares, the
/// name a reader is shown, and its ruling — measured off a drawing of it
/// rather than read out of the description, since two templates that rule a
/// page the same way say so very differently, one repeating a box downwards
/// and another tiling a cell over the sheet.
public struct RuledTemplate: Sendable, Hashable, Identifiable {
    /// The file's name — what `.content` and `.pagedata` carry.
    public let name: String
    /// The template's own name for itself, as a reader is shown it.
    public let title: String
    /// Where the template's rules lie.
    public let ruling: Ruling

    /// The file's name, which identifies the template.
    public var id: String { name }
}

extension TemplateStore {
    /// The shelves a template must be filed under to be offered as paper to
    /// write on. A perspective guide and a bass tab are ruled as evenly as a
    /// pad, and neither is a page anybody writes a letter on.
    private static let writableCategories: Set<String> = ["Lines", "Grids"]

    /// The upright templates of those shelves whose lines run evenly down
    /// the whole page — the ones a line of writing can be laid along. A
    /// template ruled over half its page, a planner, a storyboard and a
    /// staff are left out by the measurement rather than by a list of
    /// names.
    public func ruledTemplates(pageSize: CGSize) -> [RuledTemplate] {
        guard let size = Self.scanSize(pageSize) else { return [] }

        let key = Self.key(size)

        if let known = ruled.withLock({ $0[key] }) { return known }

        // Enumeration calls the host's template source, which may itself consult this store.
        let found = availableNames().compactMap { name -> RuledTemplate? in

            guard let template = template(named: name), !template.isLandscape,
                let shelves = template.categories,
                !Self.writableCategories.isDisjoint(with: shelves),
                let ruling = ruling(named: name, pageSize: pageSize)
            else { return nil }

            return RuledTemplate(name: name, title: template.name, ruling: ruling)
        }
        .sorted { ($0.ruling.pitch, $0.title) < ($1.ruling.pitch, $1.title) }
        ruled.withLock { $0[key] = found }
        return found
    }

    /// The ruling of one template, or nothing where its lines do not run
    /// evenly down the page.
    public func ruling(named name: String, pageSize: CGSize) -> Ruling? {
        guard let size = Self.scanSize(pageSize) else { return nil }

        let key = "\(name)|\(Self.key(size))"

        if let known = rulings.withLock({ $0[key] }) { return known }

        let measured = template(named: name).flatMap { TemplateScan.ruling(of: $0, pageSize: size) }
        rulings.withLock { $0[key] = measured }
        return measured
    }

    /// Key and scan the same raster. Rounding can take a positive side down to zero.
    private static func scanSize(_ size: CGSize) -> CGSize? {
        let rounded = CGSize(width: size.width.rounded(), height: size.height.rounded())

        guard PageRenderer.plausibleCanvas(rounded) != nil,
            rounded.width * rounded.height <= CGFloat(PageRenderer.maximumPagePixels)
        else { return nil }

        return rounded
    }

    /// The key of a page size in the caches.
    private static func key(_ size: CGSize) -> String {
        "\(Int(size.width))x\(Int(size.height))"
    }
}
