import CoreGraphics

/// Size of the floating display panel of the fullscreen timeline: the other displays recorded at the playhead,
/// with a compact row for the display on screen.
///
/// The panel is anchored to the top-trailing corner, below the close button and above the tape and its
/// controls, and it always fits between those edges. Every other display gets a thumbnail boxed at its own
/// aspect ratio. When the column would pass the room available, thumbnails narrow down to a minimum width, then
/// wrap into more columns, and only then narrow further. Nothing scrolls, and nothing depends on where the panel
/// was dragged before.
struct DisplayStackLayout: Equatable {
    struct Metrics: Equatable {
        /// Thumbnail width when there is room.
        var preferredThumbnailWidth: CGFloat
        /// Narrowest thumbnail before the panel wraps into another column.
        var minimumThumbnailWidth: CGFloat
        var spacing: CGFloat
        /// Inner padding of the panel, on every side.
        var padding: CGFloat
        var headerHeight: CGFloat
        var currentRowHeight: CGFloat
        var maximumColumns: Int

        /// The timeline's metrics at `scale` (`TimelineScaleFactor.current`).
        static func timeline(scale: CGFloat) -> Metrics {
            Metrics(
                preferredThumbnailWidth: (232 * scale).rounded(),
                minimumThumbnailWidth: (132 * scale).rounded(),
                spacing: 8,
                padding: 10,
                headerHeight: (26 * scale).rounded(),
                currentRowHeight: (36 * scale).rounded(),
                maximumColumns: 3
            )
        }
    }

    /// Box height relative to its width: portrait displays get a square box, ultrawide ones one no flatter
    /// than 10:3. The picture is fitted inside, never cropped.
    static let heightToWidthRange: ClosedRange<CGFloat> = 0.3...1.0
    /// Used while a display's pixel size is unknown (still frames carry none until decoded).
    static let defaultHeightToWidth: CGFloat = 10.0 / 16.0

    /// Thumbnail columns (1 unless one column cannot fit at the minimum width).
    let columns: Int
    let thumbnailWidth: CGFloat
    /// Height of each thumbnail row, top to bottom; thumbnails fill rows left to right in order.
    let rowHeights: [CGFloat]
    /// Outer size of the expanded panel, padding included.
    let panelSize: CGSize
    /// Outer height of the panel when minimized to its header.
    let minimizedPanelHeight: CGFloat

    /// Box height relative to width for a picture of `width` × `height` pixels.
    static func heightToWidth(width: Int?, height: Int?) -> CGFloat {
        guard let width, let height, width > 0, height > 0 else { return defaultHeightToWidth }
        return clampedHeightToWidth(CGFloat(height) / CGFloat(width))
    }

    static func clampedHeightToWidth(_ value: CGFloat) -> CGFloat {
        guard value.isFinite, value > 0 else { return defaultHeightToWidth }
        return min(max(value, heightToWidthRange.lowerBound), heightToWidthRange.upperBound)
    }

    /// - Parameters:
    ///   - available: room for the whole panel (padding included) between the timeline chrome.
    ///   - thumbnailHeightToWidth: one value per other display, in display order.
    ///   - showsCurrentRow: whether the panel lists the display on screen above the thumbnails.
    static func make(
        available: CGSize,
        thumbnailHeightToWidth: [CGFloat],
        showsCurrentRow: Bool,
        metrics: Metrics
    ) -> DisplayStackLayout {
        let chrome = metrics.padding * 2
        let minimizedHeight = chrome + metrics.headerHeight
        let fixedHeight = minimizedHeight + (showsCurrentRow ? metrics.spacing + metrics.currentRowHeight : 0)
        let ratios = thumbnailHeightToWidth.map(clampedHeightToWidth)

        guard !ratios.isEmpty else {
            let width = max(1, min(metrics.preferredThumbnailWidth, available.width - chrome))
            return DisplayStackLayout(
                columns: 1,
                thumbnailWidth: width,
                rowHeights: [],
                panelSize: CGSize(width: width + chrome, height: fixedHeight),
                minimizedPanelHeight: minimizedHeight
            )
        }

        let maximumColumns = max(1, min(metrics.maximumColumns, ratios.count))
        var chosen: (columns: Int, width: CGFloat)?
        for columns in 1...maximumColumns {
            let rows = rowHeightToWidth(ratios, columns: columns)
            // Each row sits below the header, the current row or the previous row, one spacing apart.
            let verticalRoom = available.height - fixedHeight - CGFloat(rows.count) * metrics.spacing
            let widthForHeight = verticalRoom / rows.reduce(0, +)
            let widthForWidth = (available.width - chrome - CGFloat(columns - 1) * metrics.spacing) / CGFloat(columns)
            let width = min(metrics.preferredThumbnailWidth, widthForHeight, widthForWidth)
            if width >= metrics.minimumThumbnailWidth {
                chosen = (columns, width)
                break
            }
            if chosen.map({ width > $0.width }) ?? true {
                chosen = (columns, width)
            }
        }

        let columns = chosen?.columns ?? 1
        let width = max(1, (chosen?.width ?? metrics.minimumThumbnailWidth).rounded(.down))
        let rowHeights = rowHeightToWidth(ratios, columns: columns).map { max(1, (width * $0).rounded(.down)) }
        let panelWidth = chrome + CGFloat(columns) * width + CGFloat(columns - 1) * metrics.spacing
        let panelHeight = fixedHeight + rowHeights.reduce(0, +) + CGFloat(rowHeights.count) * metrics.spacing
        return DisplayStackLayout(
            columns: columns,
            thumbnailWidth: width,
            rowHeights: rowHeights,
            panelSize: CGSize(width: panelWidth, height: panelHeight),
            minimizedPanelHeight: minimizedHeight
        )
    }

    /// Rows of `columns` thumbnails each, as the tallest box in the row.
    private static func rowHeightToWidth(_ ratios: [CGFloat], columns: Int) -> [CGFloat] {
        stride(from: 0, to: ratios.count, by: columns).map { start in
            ratios[start..<min(start + columns, ratios.count)].max() ?? defaultHeightToWidth
        }
    }

    /// Index ranges of the thumbnails in each row, for `count` thumbnails.
    func rowRanges(count: Int) -> [Range<Int>] {
        stride(from: 0, to: count, by: max(1, columns)).map { start in
            start..<min(start + max(1, columns), count)
        }
    }
}
