import SwiftUI

/// Packs the rack's panels into rows: a panel tagged full width (see
/// `IsFullWidthKey`) always starts a row of its own, and every other panel
/// joins the row already being built as long as doing so does not ask
/// anything in it — the row's existing members, or itself — to go narrower
/// than its own real minimum width.
///
/// That minimum is measured from the panel itself — `sizeThatFits(.unspecified)`
/// — rather than restated as a formula the way `RackScreen.minimumWindowWidth`
/// still does for the window's own floor. A restated formula is what this
/// replaced, and it undercounted anything sized by its own text: a preset's
/// name, a device's name, a reverb preset's legend. There is no way to know a
/// rendered string's width without asking SwiftUI to measure it, and this is
/// exactly that question, asked of the real view instead of guessed at from
/// outside it — so a row this builds can never ask a panel to clip.
struct RackTileLayout: Layout {
    var spacing: CGFloat

    /// Set via `.layoutValue(key:value:)` on each panel — whether it takes a
    /// full row regardless of what would otherwise fit beside it. Mirrors
    /// `EngineController.fullWidthPanels`, which is what a screen actually
    /// reads to set this.
    struct IsFullWidthKey: LayoutValueKey {
        static let defaultValue = false
    }

    struct Cache {
        let naturalWidths: [CGFloat]
        let isFullWidth: [Bool]
    }

    private struct Column {
        let index: Int
        let naturalWidth: CGFloat
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(
            naturalWidths: subviews.map { $0.sizeThatFits(.unspecified).width },
            isFullWidth: subviews.map { $0[IsFullWidthKey.self] }
        )
    }

    func sizeThatFits(
        proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
    ) -> CGSize {
        let width = proposal.width ?? (
            cache.naturalWidths.reduce(0, +) + spacing * CGFloat(max(subviews.count - 1, 0))
        )
        let rows = packRows(cache: cache, availableWidth: width)
        let rowsHeight = rows.reduce(CGFloat.zero) { height, row in
            let widths = columnWidths(for: row, totalWidth: width)
            return height + rowHeight(row, subviews: subviews, columnWidths: widths)
        }
        let gaps = spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: rowsHeight + gaps)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
    ) {
        let rows = packRows(cache: cache, availableWidth: bounds.width)
        var y = bounds.minY
        for row in rows {
            let widths = columnWidths(for: row, totalWidth: bounds.width)
            let height = rowHeight(row, subviews: subviews, columnWidths: widths)
            var x = bounds.minX
            for (column, width) in zip(row, widths) {
                subviews[column.index].place(
                    at: CGPoint(x: x, y: y),
                    proposal: ProposedViewSize(width: width, height: height)
                )
                x += width + spacing
            }
            y += height + spacing
        }
    }

    private func packRows(cache: Cache, availableWidth: CGFloat) -> [[Column]] {
        var rows: [[Column]] = []
        var current: [Column] = []
        var currentMinimumSum: CGFloat = 0

        func flush() {
            guard !current.isEmpty else { return }
            rows.append(current)
            current = []
            currentMinimumSum = 0
        }

        for (index, minimum) in cache.naturalWidths.enumerated() {
            let column = Column(index: index, naturalWidth: minimum)
            if cache.isFullWidth[index] {
                flush()
                rows.append([column])
                continue
            }

            let candidateSpacing = spacing * CGFloat(current.count)
            if currentMinimumSum + minimum + candidateSpacing > availableWidth {
                flush()
            }
            current.append(column)
            currentMinimumSum += minimum
        }
        flush()
        return rows
    }

    /// Start each column at its measured width and share any extra space.
    private func columnWidths(for row: [Column], totalWidth: CGFloat) -> [CGFloat] {
        let totalSpacing = spacing * CGFloat(row.count - 1)
        let minimumWidth = row.reduce(CGFloat.zero) { $0 + $1.naturalWidth }
        let extra = max(totalWidth - totalSpacing - minimumWidth, 0) / CGFloat(row.count)
        return row.map { $0.naturalWidth + extra }
    }

    private func rowHeight(_ row: [Column], subviews: Subviews, columnWidths: [CGFloat]) -> CGFloat {
        zip(row, columnWidths).map { column, width in
            subviews[column.index].sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }.max() ?? 0
    }
}
