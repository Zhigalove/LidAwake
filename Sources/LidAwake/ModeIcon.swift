import AppKit
import LidAwakeCore
import SwiftUI

/// The mode shapes, drawn on a 24 × 24 grid with y pointing down.
enum ModeIcon {
    struct Glyph {
        let filled: CGPath
        let stroked: CGPath
    }

    static let gridSize: CGFloat = 24
    static let strokeStyle = StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)

    static func glyph(for mode: Mode) -> Glyph {
        switch mode {
        case .off: return Glyph(filled: CGMutablePath(), stroked: combined(screen, stand))
        case .keepScreenOn: return Glyph(filled: screen, stroked: combined(screen, stand))
        case .lidClosed: return Glyph(filled: rayCutouts, stroked: combined(screen, stand))
        case .lidClosedScreenOn: return Glyph(filled: combined(screen, rayCutouts), stroked: combined(screen, stand))
        }
    }

    /// A template image for the menu bar; the system picks its color.
    static func menuBarImage(for mode: Mode) -> NSImage {
        menuBarImages[mode] ?? NSImage()
    }

    private static let menuBarImages = Dictionary(uniqueKeysWithValues: Mode.allCases.map { ($0, image(for: $0, size: 18)) })

    private static func image(for mode: Mode, size: CGFloat) -> NSImage {
        let glyph = glyph(for: mode)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: rect.width / gridSize, y: rect.height / gridSize)
            context.setFillColor(.black)
            context.addPath(glyph.filled)
            context.fillPath(using: .evenOdd)
            context.setStrokeColor(.black)
            context.setLineWidth(strokeStyle.lineWidth)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.addPath(glyph.stroked)
            context.strokePath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "LidAwake"
        return image
    }

    private static let screen = CGPath(
        roundedRect: CGRect(x: 5, y: 5.5, width: 14, height: 9.5),
        cornerWidth: 1.6,
        cornerHeight: 1.6,
        transform: nil
    )

    private static let stand = lines([(CGPoint(x: 2.5, y: 18.5), CGPoint(x: 21.5, y: 18.5))])

    // Three rays inside the display, inset from the frame. The same shapes are transparent holes
    // in the screen-on icon and filled rays in the lid-closed icon, so the two glyphs overlaid
    // make up the Keep Screen On screen exactly.
    private static let screenRays = lines([
        (CGPoint(x: 12, y: 8.7), CGPoint(x: 12, y: 11.0)),
        (CGPoint(x: 8.05, y: 10.0), CGPoint(x: 9.26, y: 11.8)),
        (CGPoint(x: 15.95, y: 10.0), CGPoint(x: 14.74, y: 11.8)),
    ])

    private static let rayCutouts = screenRays.copy(
        strokingWithWidth: strokeStyle.lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 10
    )

    private static func lines(_ segments: [(CGPoint, CGPoint)]) -> CGPath {
        let path = CGMutablePath()
        for (start, end) in segments {
            path.move(to: start)
            path.addLine(to: end)
        }
        return path
    }

    private static func combined(_ paths: CGPath...) -> CGPath {
        let path = CGMutablePath()
        paths.forEach { path.addPath($0) }
        return path
    }
}

/// The mode shape in the current foreground style.
struct ModeIconView: View {
    let mode: Mode

    var body: some View {
        Canvas { context, size in
            let glyph = ModeIcon.glyph(for: mode)
            context.scaleBy(x: size.width / ModeIcon.gridSize, y: size.height / ModeIcon.gridSize)
            context.fill(Path(glyph.filled), with: .foreground, style: FillStyle(eoFill: true))
            context.stroke(Path(glyph.stroked), with: .foreground, style: ModeIcon.strokeStyle)
        }
        .accessibilityHidden(true)
    }
}

struct MenuBarIcon: View {
    @ObservedObject var controller: ModeController

    var body: some View {
        Image(nsImage: ModeIcon.menuBarImage(for: controller.shownMode))
            .accessibilityLabel(Text(verbatim: "LidAwake"))
    }
}
