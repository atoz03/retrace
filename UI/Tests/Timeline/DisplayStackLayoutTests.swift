import CoreGraphics
import XCTest
@testable import Retrace

/// The display panel must fit every other display between the timeline's close button and its tape, boxed at
/// the display's own aspect ratio.
@MainActor
final class DisplayStackLayoutTests: XCTestCase {
    private let metrics = DisplayStackLayout.Metrics.timeline(scale: 1)

    /// Room for the panel on a screen of `width` × `height` points, with the insets `SimpleTimelineView` keeps.
    private func available(height: CGFloat, width: CGFloat = 1440) -> CGSize {
        let top: CGFloat = 24 + 12 + 44 + 12
        let bottom = SimpleTimelineView.displayStackBottomInset
        return CGSize(width: width - 48, height: height - top - bottom)
    }

    func testTwoDisplaysGetAFullSizeThumbnailAtTheirAspectRatio() {
        let layout = DisplayStackLayout.make(
            available: available(height: 1080),
            thumbnailHeightToWidth: [DisplayStackLayout.heightToWidth(width: 3840, height: 2160)],
            showsCurrentRow: true,
            metrics: metrics
        )
        XCTAssertEqual(layout.columns, 1)
        XCTAssertEqual(layout.thumbnailWidth, metrics.preferredThumbnailWidth)
        XCTAssertEqual(layout.rowHeights, [(metrics.preferredThumbnailWidth * 9 / 16).rounded(.down)])
        XCTAssertEqual(layout.panelSize.width, metrics.preferredThumbnailWidth + metrics.padding * 2)
        let expectedHeight = metrics.padding * 2 + metrics.headerHeight
            + metrics.spacing + metrics.currentRowHeight
            + metrics.spacing + layout.rowHeights[0]
        XCTAssertEqual(layout.panelSize.height, expectedHeight)
        XCTAssertEqual(layout.minimizedPanelHeight, metrics.padding * 2 + metrics.headerHeight)
    }

    func testEveryDisplayFitsWithoutScrollingOnShortAndTallScreens() {
        let shapes: [CGFloat] = [
            DisplayStackLayout.heightToWidth(width: 2560, height: 1440),
            DisplayStackLayout.heightToWidth(width: 1080, height: 1920), // portrait
            DisplayStackLayout.heightToWidth(width: 5120, height: 1440), // ultrawide
            DisplayStackLayout.heightToWidth(width: nil, height: nil),   // still frame, size unknown
        ]
        for screenHeight in stride(from: CGFloat(600), through: 1600, by: 125) {
            for count in 1...8 {
                let ratios = (0..<count).map { shapes[$0 % shapes.count] }
                let room = available(height: screenHeight)
                let layout = DisplayStackLayout.make(
                    available: room,
                    thumbnailHeightToWidth: ratios,
                    showsCurrentRow: true,
                    metrics: metrics
                )
                let context = "screen height \(screenHeight), \(count) other displays"
                XCTAssertLessThanOrEqual(layout.panelSize.height, room.height, context)
                XCTAssertLessThanOrEqual(layout.panelSize.width, room.width, context)
                XCTAssertLessThanOrEqual(layout.thumbnailWidth, metrics.preferredThumbnailWidth, context)
                XCTAssertEqual(layout.rowRanges(count: count).count, layout.rowHeights.count, context)
                XCTAssertEqual(layout.rowRanges(count: count).flatMap { Array($0) }, Array(0..<count), context)
                for (row, range) in layout.rowRanges(count: count).enumerated() {
                    let tallest = ratios[range].max() ?? 0
                    XCTAssertEqual(layout.rowHeights[row], (layout.thumbnailWidth * tallest).rounded(.down), context)
                }
            }
        }
    }

    func testWrapsIntoMoreColumnsBeforeNarrowingPastTheMinimum() {
        let ratios = Array(repeating: DisplayStackLayout.defaultHeightToWidth, count: 8)
        let room = CGSize(width: 1392, height: 400)
        let layout = DisplayStackLayout.make(
            available: room,
            thumbnailHeightToWidth: ratios,
            showsCurrentRow: true,
            metrics: metrics
        )
        XCTAssertEqual(layout.columns, 3)
        XCTAssertGreaterThanOrEqual(layout.thumbnailWidth, metrics.minimumThumbnailWidth)
        XCTAssertEqual(layout.rowHeights.count, 3)
        XCTAssertLessThanOrEqual(layout.panelSize.height, room.height)
        XCTAssertEqual(layout.rowRanges(count: 8), [0..<3, 3..<6, 6..<8])
    }

    func testShapesAreClampedToASquareOrTenByThreeBox() {
        XCTAssertEqual(DisplayStackLayout.heightToWidth(width: 1080, height: 1920), 1.0)
        XCTAssertEqual(DisplayStackLayout.heightToWidth(width: 7680, height: 1080), 0.3)
        XCTAssertEqual(DisplayStackLayout.heightToWidth(width: 1440, height: 900), 0.625)
        XCTAssertEqual(DisplayStackLayout.heightToWidth(width: 0, height: 900), DisplayStackLayout.defaultHeightToWidth)
        XCTAssertEqual(DisplayStackLayout.clampedHeightToWidth(.nan), DisplayStackLayout.defaultHeightToWidth)
    }

    func testCurrentDisplayOnlyKeepsThePreferredWidth() {
        let layout = DisplayStackLayout.make(
            available: available(height: 900),
            thumbnailHeightToWidth: [],
            showsCurrentRow: true,
            metrics: metrics
        )
        XCTAssertEqual(layout.rowHeights, [])
        XCTAssertEqual(layout.panelSize.width, metrics.preferredThumbnailWidth + metrics.padding * 2)
        XCTAssertEqual(
            layout.panelSize.height,
            metrics.padding * 2 + metrics.headerHeight + metrics.spacing + metrics.currentRowHeight
        )
    }
}
