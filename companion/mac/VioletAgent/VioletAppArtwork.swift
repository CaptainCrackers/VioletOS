import SwiftUI

/// Swiss Editorial Light color palette matching `apps/open/home/src/ui.rs`.
/// The apps shelf's palette, in the app's values (Style.swift).
enum VioletPalette {
    static let bgAlabaster = Violet.ground
    static let cardWhite = Color.white
    static let cardBorder = Color(white: 0.9)
    static let divider = Color(white: 0.9)
    static let heroDark = Color(white: 0.15)
    static let ink = Color(white: 0.12)
    static let inkBody = Color(white: 0.3)
    static let muted = Color(white: 0.45)
    static let dim = Color(white: 0.66)
    static let openBg = Color(white: 0.93)
    static let cobalt = Color(white: 0.12)
    static let good = Color(white: 0.3)
    static let emeraldDot = Violet.live
    static let amber = Violet.live
    static let danger = Color(red: 0.78, green: 0.22, blue: 0.2)
    static let vermilion = Violet.live
    static let voiceBlue = Color(white: 0.12)
}

/// Squircle icon view matching VioletOS Home's Swiss vector artwork and Person-App portraits.
struct VioletAppIconView: View {
    let app: PhoneApp
    let iconDirectory: URL
    var size: CGFloat = 78
    var pressed: Bool = false

    private var cornerRadius: CGFloat { size * (30.0 / 128.0) }

    var body: some View {
        ZStack {
            if let url = PhoneAppCatalog.customIconURL(for: app.name, in: iconDirectory),
               let img = NSImage(contentsOf: url) {
                photoTile(img)
            } else {
                vectorTile
            }
        }
        .frame(width: size, height: size)
        .shadow(color: VioletPalette.ink.opacity(pressed ? 0.02 : 0.07), radius: pressed ? 2 : 5, x: 0, y: pressed ? 1 : 3)
        .offset(y: pressed ? 1.5 : 0)
    }

    private func photoTile(_ image: NSImage) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size - 2, height: size - 2)
                .clipShape(RoundedRectangle(cornerRadius: max(4, cornerRadius - 1), style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: max(4, cornerRadius - 1), style: .continuous)
                        .fill(pressed ? VioletPalette.ink.opacity(0.14) : .clear)
                )
                .padding(1)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(VioletPalette.cardBorder)
                )

            // Subtle live emerald presence dot matching `draw_photo_tile`
            let dotRing = max(8, size * 0.14)
            let dotCore = max(5, size * 0.092)
            Circle()
                .fill(VioletPalette.cardWhite)
                .frame(width: dotRing, height: dotRing)
                .overlay(
                    Circle()
                        .fill(VioletPalette.emeraldDot)
                        .frame(width: dotCore, height: dotCore)
                )
                .offset(x: -size * 0.06, y: -size * 0.06)
        }
    }

    private var vectorTile: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return shape
            .fill(pressed ? VioletPalette.openBg : VioletPalette.cardWhite)
            .overlay(shape.stroke(VioletPalette.cardBorder, lineWidth: 1))
            .overlay {
                Canvas { ctx, sz in
                    let s = min(sz.width, sz.height) / 128.0
                    ctx.scaleBy(x: s, y: s)
                    drawVectorIcon(ctx: &ctx, name: app.name, title: PhoneAppCatalog.displayLabel(for: app))
                }
                .clipShape(shape)
            }
    }

    private func drawVectorIcon(ctx: inout GraphicsContext, name: String, title: String) {
        let cx: CGFloat = 64
        let cy: CGFloat = 64

        func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ color: Color) {
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)), with: .color(color))
        }
        func rrect(_ rect: CGRect, _ rad: CGFloat, _ color: Color) {
            ctx.fill(Path(roundedRect: rect, cornerRadius: rad), with: .color(color))
        }
        func line(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat, _ w: CGFloat, _ color: Color) {
            var p = Path()
            p.move(to: CGPoint(x: x0, y: y0))
            p.addLine(to: CGPoint(x: x1, y: y1))
            ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round))
        }
        func tri(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ color: Color) {
            var p = Path()
            p.move(to: p0)
            p.addLine(to: p1)
            p.addLine(to: p2)
            p.closeSubpath()
            ctx.fill(p, with: .color(color))
        }
        func arc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ w: CGFloat, _ fromMath: CGFloat, _ toMath: CGFloat, _ color: Color) {
            // Convert `violet::Canvas::arc` math angles (0=right, positive=up) to CoreGraphics (y-down).
            var p = Path()
            p.addArc(center: CGPoint(x: x, y: y), radius: r, startAngle: .radians(-fromMath), endAngle: .radians(-toMath), clockwise: true)
            ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: w, lineCap: .round))
        }

        func poly(_ pts: [(CGFloat, CGFloat)], _ w: CGFloat, _ color: Color) {
            var p = Path()
            p.addLines(pts.map { CGPoint(x: $0.0, y: $0.1) })
            ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round))
        }
        func ring(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ w: CGFloat, _ color: Color) {
            ctx.stroke(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)), with: .color(color), lineWidth: w)
        }

        switch name {
        case "locomo", "music":
            circle(cx - 20, cy + 22, 13.5, VioletPalette.vermilion)
            circle(cx + 16, cy + 16, 13.5, VioletPalette.vermilion)
            line(cx - 8.5, cy + 20, cx - 8.5, cy - 26, 8.0, VioletPalette.vermilion)
            line(cx + 27.5, cy + 14, cx + 27.5, cy - 34, 8.0, VioletPalette.vermilion)
            line(cx - 11, cy - 25, cx + 30, cy - 33, 13.0, VioletPalette.vermilion)

        case "afterglow":
            // a screen with the last light on its horizon
            rrect(CGRect(x: cx - 36, y: cy - 26, width: 72, height: 52), 13, VioletPalette.heroDark)
            circle(cx, cy + 8, 15, VioletPalette.amber)
            rrect(CGRect(x: cx - 20, y: cy + 8, width: 40, height: 16), 0, VioletPalette.heroDark)
            line(cx - 22, cy + 9, cx + 22, cy + 9, 3.0, VioletPalette.amber)

        case "kino":
            rrect(CGRect(x: cx - 38, y: cy - 27, width: 76, height: 54), 15, VioletPalette.vermilion)
            tri(CGPoint(x: cx - 9, y: cy - 14), CGPoint(x: cx - 9, y: cy + 14), CGPoint(x: cx + 15, y: cy), VioletPalette.cardWhite)

        case "hypernova":
            tri(CGPoint(x: cx, y: cy - 38), CGPoint(x: cx - 32, y: cy + 26), CGPoint(x: cx, y: cy + 10), VioletPalette.cobalt)
            tri(CGPoint(x: cx, y: cy - 38), CGPoint(x: cx + 32, y: cy + 26), CGPoint(x: cx, y: cy + 10), VioletPalette.cobalt)
            tri(CGPoint(x: cx, y: cy + 16), CGPoint(x: cx - 11, y: cy + 27), CGPoint(x: cx, y: cy + 40), VioletPalette.vermilion)
            tri(CGPoint(x: cx, y: cy + 16), CGPoint(x: cx + 11, y: cy + 27), CGPoint(x: cx, y: cy + 40), VioletPalette.vermilion)

        case "moonlander":
            circle(cx, cy - 10, 24, VioletPalette.amber)
            rrect(CGRect(x: cx - 26, y: cy - 4, width: 52, height: 20), 0, VioletPalette.cardWhite)
            rrect(CGRect(x: cx - 26, y: cy - 4, width: 52, height: 13), 5, VioletPalette.heroDark)
            line(cx - 16, cy + 7, cx - 28, cy + 30, 6, VioletPalette.heroDark)
            line(cx + 16, cy + 7, cx + 28, cy + 30, 6, VioletPalette.heroDark)
            line(cx - 35, cy + 30, cx - 21, cy + 30, 5.5, VioletPalette.heroDark)
            line(cx + 21, cy + 30, cx + 35, cy + 30, 5.5, VioletPalette.heroDark)
            circle(cx, cy + 24, 6.5, VioletPalette.vermilion)

        case "orbit":
            arc(cx, cy, 34, 4.5, 0.35, 2.0 * .pi - 0.55, VioletPalette.heroDark)
            circle(cx, cy, 18, VioletPalette.cobalt)
            circle(cx - 5, cy - 5, 6, Color.white.opacity(0.45))
            circle(cx + 26, cy - 22, 8, VioletPalette.vermilion)

        case "stack":
            rrect(CGRect(x: cx - 36, y: cy + 16, width: 72, height: 14), 4, VioletPalette.heroDark)
            rrect(CGRect(x: cx - 30, y: cy - 1, width: 60, height: 14), 4, VioletPalette.cobalt)
            rrect(CGRect(x: cx - 24, y: cy - 18, width: 48, height: 14), 4, VioletPalette.amber)
            rrect(CGRect(x: cx - 14, y: cy - 35, width: 36, height: 14), 4, VioletPalette.vermilion)

        case "agent":
            circle(cx, cy, 34, VioletPalette.heroDark)
            tri(CGPoint(x: cx, y: cy - 22), CGPoint(x: cx - 7, y: cy), CGPoint(x: cx + 7, y: cy), VioletPalette.cardWhite)
            tri(CGPoint(x: cx, y: cy + 22), CGPoint(x: cx - 7, y: cy), CGPoint(x: cx + 7, y: cy), VioletPalette.cardWhite)
            tri(CGPoint(x: cx - 22, y: cy), CGPoint(x: cx, y: cy - 7), CGPoint(x: cx, y: cy + 7), VioletPalette.cardWhite)
            tri(CGPoint(x: cx + 22, y: cy), CGPoint(x: cx, y: cy - 7), CGPoint(x: cx, y: cy + 7), VioletPalette.cardWhite)
            circle(cx, cy, 6.5, VioletPalette.cobalt)

        case "violet-repos":
            line(cx, cy - 32, cx - 28, cy + 30, 10, VioletPalette.cobalt)
            line(cx, cy - 32, cx + 28, cy + 30, 10, VioletPalette.cobalt)
            line(cx - 26, cy + 12, cx + 26, cy + 12, 9.5, VioletPalette.cobalt)

        case "obskura":
            rrect(CGRect(x: cx - 18, y: cy - 30, width: 36, height: 16), 6, VioletPalette.heroDark)
            rrect(CGRect(x: cx - 38, y: cy - 20, width: 76, height: 50), 12, VioletPalette.heroDark)
            circle(cx, cy + 5, 17.5, VioletPalette.cardWhite)
            circle(cx, cy + 5, 11.5, VioletPalette.cobalt)
            circle(cx + 25, cy - 9, 3.2, VioletPalette.cardWhite)

        case "buzz":
            rrect(CGRect(x: cx - 34, y: cy - 22, width: 46, height: 24), 12, VioletPalette.good)
            rrect(CGRect(x: cx - 12, y: cy + 2, width: 46, height: 24), 12, VioletPalette.cobalt)

        case "settings":
            rrect(CGRect(x: cx - 34, y: cy - 19, width: 68, height: 8), 4, VioletPalette.divider)
            rrect(CGRect(x: cx - 34, y: cy - 19, width: 44, height: 8), 4, VioletPalette.heroDark)
            circle(cx + 12, cy - 15, 11.5, VioletPalette.heroDark)
            rrect(CGRect(x: cx - 34, y: cy + 11, width: 68, height: 8), 4, VioletPalette.divider)
            rrect(CGRect(x: cx - 12, y: cy + 11, width: 46, height: 8), 4, VioletPalette.vermilion)
            circle(cx - 12, cy + 15, 11.5, VioletPalette.vermilion)

        case "podcasts":
            arc(cx, cy - 2, 32, 4.4, .pi * 0.08, .pi * 0.92, VioletPalette.heroDark)
            arc(cx, cy - 2, 21, 4.4, .pi * 0.14, .pi * 0.86, VioletPalette.cobalt)
            circle(cx, cy - 2, 9.5, VioletPalette.vermilion)
            rrect(CGRect(x: cx - 6, y: cy + 11, width: 12, height: 21), 5, VioletPalette.vermilion)

        case "books":
            rrect(CGRect(x: cx - 32, y: cy - 30, width: 64, height: 60), 8, VioletPalette.cobalt)
            rrect(CGRect(x: cx - 24, y: cy - 24, width: 22, height: 46), 3, VioletPalette.cardWhite)
            rrect(CGRect(x: cx + 2, y: cy - 24, width: 22, height: 46), 3, VioletPalette.cardWhite)
            rrect(CGRect(x: cx + 11, y: cy - 24, width: 8, height: 22), 1, VioletPalette.vermilion)

        case "meld":
            circle(cx - 14, cy + 6, 23, VioletPalette.amber)
            circle(cx + 14, cy - 6, 23, VioletPalette.cobalt)
            circle(cx - 21, cy - 1, 6, Color.white.opacity(0.5))
            circle(cx + 8, cy - 13, 6, Color.white.opacity(0.45))

        case "bastion":
            rrect(CGRect(x: cx - 28, y: cy - 14, width: 56, height: 46), 6, VioletPalette.heroDark)
            rrect(CGRect(x: cx - 28, y: cy - 30, width: 15, height: 20), 3, VioletPalette.heroDark)
            rrect(CGRect(x: cx - 7, y: cy - 30, width: 14, height: 20), 3, VioletPalette.heroDark)
            rrect(CGRect(x: cx + 13, y: cy - 30, width: 15, height: 20), 3, VioletPalette.heroDark)
            circle(cx, cy + 9, 10, VioletPalette.cobalt)
            circle(cx, cy + 9, 4.5, VioletPalette.cardWhite)

        case "skybreak":
            arc(cx, cy + 4, 32, 5.0, .pi * 0.12, .pi * 0.88, VioletPalette.amber)
            tri(CGPoint(x: cx, y: cy - 30), CGPoint(x: cx - 28, y: cy + 22), CGPoint(x: cx + 28, y: cy + 22), VioletPalette.cobalt)
            tri(CGPoint(x: cx, y: cy + 2), CGPoint(x: cx - 12, y: cy + 24), CGPoint(x: cx + 12, y: cy + 24), VioletPalette.cardWhite)

        case "violetcity":
            rrect(CGRect(x: cx - 32, y: cy - 8, width: 20, height: 38), 4, VioletPalette.amber)
            rrect(CGRect(x: cx - 10, y: cy - 30, width: 22, height: 60), 4, VioletPalette.cobalt)
            rrect(CGRect(x: cx + 14, y: cy - 16, width: 18, height: 46), 4, VioletPalette.heroDark)

        case "ladybird":
            for angle in [CGFloat.pi / 4.7, -CGFloat.pi / 4.7] {
                var oval = Path(ellipseIn: CGRect(x: -44, y: -15, width: 88, height: 30))
                oval = oval.applying(CGAffineTransform(rotationAngle: angle)).applying(CGAffineTransform(translationX: cx, y: cy))
                ctx.stroke(oval, with: .color(VioletPalette.cobalt), lineWidth: 5.5)
            }
            ctx.stroke(Path(ellipseIn: CGRect(x: cx - 29, y: cy - 31, width: 58, height: 62)), with: .color(VioletPalette.heroDark), lineWidth: 5.5)

        case "venice-storm":
            circle(cx, cy - 12, 20, VioletPalette.amber)
            arc(cx, cy + 16, 30, 6.5, .pi * 0.15, .pi * 0.85, VioletPalette.cobalt)
            arc(cx, cy + 30, 22, 5.5, .pi * 0.15, .pi * 0.85, VioletPalette.heroDark)

        case "wifi-speed", "wifispeed":
            arc(cx, cy + 12, 32, 6.5, .pi * 0.12, .pi * 0.88, VioletPalette.divider)
            arc(cx, cy + 12, 32, 6.5, .pi * 0.34, .pi * 0.88, VioletPalette.cobalt)
            line(cx, cy + 12, cx + 18, cy - 14, 5.0, VioletPalette.vermilion)
            circle(cx, cy + 12, 6, VioletPalette.heroDark)

        case "accel-test":
            circle(cx, cy, 30, VioletPalette.openBg)
            line(cx - 20, cy + 12, cx + 20, cy - 12, 5.0, VioletPalette.cobalt)
            line(cx, cy - 22, cx, cy + 22, 5.0, VioletPalette.vermilion)
            circle(cx, cy, 6.5, VioletPalette.heroDark)

        case "example":
            ctx.stroke(Path(ellipseIn: CGRect(x: cx - 30, y: cy - 26, width: 60, height: 60)), with: .color(VioletPalette.heroDark), lineWidth: 5.5)
            rrect(CGRect(x: cx - 9, y: cy - 37, width: 18, height: 7), 3, VioletPalette.heroDark)
            line(cx, cy + 4, cx + 16, cy - 12, 5.0, VioletPalette.vermilion)
            circle(cx, cy + 4, 4.5, VioletPalette.heroDark)

        case "recorder":
            line(cx - 26, cy - 9, cx - 26, cy + 9, 5.5, VioletPalette.heroDark)
            line(cx - 13, cy - 21, cx - 13, cy + 21, 5.5, VioletPalette.heroDark)
            line(cx, cy - 32, cx, cy + 32, 5.5, VioletPalette.vermilion)
            line(cx + 13, cy - 15, cx + 13, cy + 15, 5.5, VioletPalette.heroDark)
            line(cx + 26, cy - 6, cx + 26, cy + 6, 5.5, VioletPalette.heroDark)

        case "compass":
            ring(cx, cy, 31, 5.5, VioletPalette.heroDark)
            tri(CGPoint(x: cx + 18, y: cy - 18), CGPoint(x: cx - 7, y: cy - 7), CGPoint(x: cx + 7, y: cy + 7), VioletPalette.vermilion)
            tri(CGPoint(x: cx - 18, y: cy + 18), CGPoint(x: cx - 7, y: cy - 7), CGPoint(x: cx + 7, y: cy + 7), VioletPalette.heroDark)
            circle(cx, cy, 3.2, VioletPalette.cardWhite)

        case "calculator":
            rrect(CGRect(x: cx - 29, y: cy - 31, width: 58, height: 18), 5, VioletPalette.heroDark)
            rrect(CGRect(x: cx - 29, y: cy - 7, width: 26, height: 16), 5, VioletPalette.cobalt)
            rrect(CGRect(x: cx + 3, y: cy - 7, width: 26, height: 16), 5, VioletPalette.cobalt)
            rrect(CGRect(x: cx - 29, y: cy + 15, width: 26, height: 16), 5, VioletPalette.cobalt)
            rrect(CGRect(x: cx + 3, y: cy + 15, width: 26, height: 16), 5, VioletPalette.vermilion)

        case "notes":
            rrect(CGRect(x: cx - 34, y: cy - 34, width: 68, height: 68), 14, VioletPalette.openBg)
            line(cx - 20, cy - 18, cx + 20, cy - 18, 5.5, VioletPalette.heroDark)
            line(cx - 20, cy - 3, cx + 20, cy - 3, 5.5, VioletPalette.heroDark)
            line(cx - 20, cy + 12, cx + 6, cy + 12, 5.5, VioletPalette.vermilion)

        case "maps":
            poly([(cx - 24, cy + 24), (cx - 8, cy - 4), (cx + 8, cy + 10), (cx + 22, cy - 20)], 5.5, VioletPalette.heroDark)
            circle(cx - 24, cy + 24, 7, VioletPalette.heroDark)
            circle(cx + 22, cy - 20, 10, VioletPalette.vermilion)
            circle(cx + 22, cy - 20, 3.6, VioletPalette.cardWhite)

        case "health":
            circle(cx, cy, 34, VioletPalette.openBg)
            poly([(cx - 26, cy), (cx - 13, cy), (cx - 5, cy - 20), (cx + 6, cy + 18), (cx + 13, cy), (cx + 24, cy)], 5.5, VioletPalette.heroDark)
            circle(cx + 24, cy, 6.5, VioletPalette.vermilion)

        case "chess":
            circle(cx, cy - 21, 12.5, VioletPalette.heroDark)
            tri(CGPoint(x: cx, y: cy - 22), CGPoint(x: cx - 18, y: cy + 20), CGPoint(x: cx + 18, y: cy + 20), VioletPalette.heroDark)
            rrect(CGRect(x: cx - 15, y: cy - 10, width: 30, height: 5), 2.5, VioletPalette.cardWhite)
            rrect(CGRect(x: cx - 25, y: cy + 20, width: 50, height: 12), 4, VioletPalette.vermilion)

        case "arcade":
            line(cx, cy + 14, cx, cy - 12, 6, VioletPalette.heroDark)
            circle(cx, cy - 20, 13, VioletPalette.vermilion)
            rrect(CGRect(x: cx - 31, y: cy + 14, width: 62, height: 18), 7, VioletPalette.heroDark)
            circle(cx + 19, cy + 23, 3.5, VioletPalette.cardWhite)

        case "pixels":
            for row in 0..<3 {
                for col in 0..<3 {
                    let on = row == col || row + col == 2
                    let color = row == 1 && col == 1 ? VioletPalette.vermilion : (on ? VioletPalette.heroDark : VioletPalette.divider)
                    circle(cx + CGFloat(col - 1) * 22, cy + CGFloat(row - 1) * 22, 7.5, color)
                }
            }

        case "pixelstudio-d":
            for row in 0..<3 {
                for col in (2 - row)..<3 {
                    let color = row == 0 ? VioletPalette.vermilion : (row + col == 2 ? VioletPalette.cobalt : VioletPalette.heroDark)
                    rrect(CGRect(x: cx - 31 + CGFloat(col) * 21, y: cy - 31 + CGFloat(row) * 21, width: 20, height: 20), 3, color)
                }
            }

        case "store":
            poly([(cx - 28, cy + 8), (cx - 28, cy + 28), (cx + 28, cy + 28), (cx + 28, cy + 8)], 5.5, VioletPalette.heroDark)
            line(cx, cy - 30, cx, cy + 8, 5.5, VioletPalette.vermilion)
            poly([(cx - 13, cy - 5), (cx, cy + 8), (cx + 13, cy - 5)], 5.5, VioletPalette.vermilion)

        case "app-store":
            rrect(CGRect(x: cx - 29, y: cy - 29, width: 26, height: 26), 7, VioletPalette.heroDark)
            rrect(CGRect(x: cx + 3, y: cy - 29, width: 26, height: 26), 7, VioletPalette.heroDark)
            rrect(CGRect(x: cx - 29, y: cy + 3, width: 26, height: 26), 7, VioletPalette.heroDark)
            circle(cx + 16, cy + 16, 13, VioletPalette.vermilion)

        case "missions":
            circle(cx, cy - 26, 7, VioletPalette.vermilion)
            poly([(cx - 24, cy + 6), (cx, cy - 10), (cx + 24, cy + 6)], 5.5, VioletPalette.heroDark)
            poly([(cx - 24, cy + 26), (cx, cy + 10), (cx + 24, cy + 26)], 5.5, VioletPalette.heroDark)

        case "focus-timer":
            ring(cx, cy, 30, 6.5, VioletPalette.divider)
            arc(cx, cy, 30, 6.5, -.pi * 0.25, .pi * 0.5, VioletPalette.heroDark)
            circle(cx, cy, 8, VioletPalette.vermilion)

        case "pluck":
            for i in 0..<4 {
                let x = cx - 21 + CGFloat(i) * 14
                line(x, cy - 28, x, cy + 30, 4.5, VioletPalette.heroDark)
            }
            line(cx - 24, cy - 30, cx + 24, cy - 30, 7, VioletPalette.heroDark)
            circle(cx - 7, cy - 8, 8, VioletPalette.vermilion)
            circle(cx + 21, cy + 12, 8, VioletPalette.vermilion)

        case "sketch":
            var stroke = Path()
            stroke.move(to: CGPoint(x: cx - 30, y: cy + 20))
            stroke.addCurve(to: CGPoint(x: cx, y: cy + 2), control1: CGPoint(x: cx - 24, y: cy - 34), control2: CGPoint(x: cx - 6, y: cy + 36))
            stroke.addCurve(to: CGPoint(x: cx + 26, y: cy - 22), control1: CGPoint(x: cx + 5, y: cy - 24), control2: CGPoint(x: cx + 16, y: cy - 6))
            ctx.stroke(stroke, with: .color(VioletPalette.heroDark), style: StrokeStyle(lineWidth: 5.5, lineCap: .round, lineJoin: .round))
            circle(cx + 26, cy - 22, 8, VioletPalette.vermilion)

        case "marble-run":
            line(cx - 32, cy - 12, cx + 14, cy + 2, 5.5, VioletPalette.heroDark)
            line(cx + 32, cy + 14, cx - 14, cy + 28, 5.5, VioletPalette.heroDark)
            circle(cx - 16, cy - 19, 9, VioletPalette.vermilion)
            circle(cx + 20, cy + 6, 7, VioletPalette.cobalt)

        case "converter":
            line(cx - 30, cy - 13, cx + 18, cy - 13, 5.5, VioletPalette.heroDark)
            tri(CGPoint(x: cx + 32, y: cy - 13), CGPoint(x: cx + 15, y: cy - 25), CGPoint(x: cx + 15, y: cy - 1), VioletPalette.heroDark)
            line(cx + 30, cy + 13, cx - 18, cy + 13, 5.5, VioletPalette.vermilion)
            tri(CGPoint(x: cx - 32, y: cy + 13), CGPoint(x: cx - 15, y: cy + 1), CGPoint(x: cx - 15, y: cy + 25), VioletPalette.vermilion)

        case "pdfreader":
            rrect(CGRect(x: cx - 25, y: cy - 33, width: 50, height: 66), 7, VioletPalette.heroDark)
            tri(CGPoint(x: cx + 7, y: cy - 34), CGPoint(x: cx + 26, y: cy - 34), CGPoint(x: cx + 26, y: cy - 15), VioletPalette.cardWhite)
            tri(CGPoint(x: cx + 7, y: cy - 33), CGPoint(x: cx + 7, y: cy - 15), CGPoint(x: cx + 25, y: cy - 15), VioletPalette.vermilion)
            line(cx - 13, cy + 4, cx + 13, cy + 4, 5, VioletPalette.cardWhite)
            line(cx - 13, cy + 18, cx + 3, cy + 18, 5, VioletPalette.cardWhite)

        default:
            // An unknown app: one of six plain marks, mirrored or not, chosen by FNV-1a of the name.
            var h: UInt32 = 2_166_136_261
            for byte in name.utf8 { h = (h ^ UInt32(byte)) &* 16_777_619 }
            let f: CGFloat = (h >> 8) & 1 == 0 ? 1 : -1
            switch h % 6 {
            case 0:
                circle(cx - 8 * f, cy + 6, 24, VioletPalette.heroDark)
                circle(cx + 20 * f, cy - 20, 10, VioletPalette.vermilion)
            case 1:
                rrect(CGRect(x: cx - 22 - 10 * f, y: cy - 24, width: 44, height: 20), 10, VioletPalette.heroDark)
                rrect(CGRect(x: cx - 22 + 10 * f, y: cy + 4, width: 44, height: 20), 10, VioletPalette.vermilion)
            case 2:
                ring(cx, cy, 29, 5.5, VioletPalette.heroDark)
                circle(cx + 9 * f, cy + 9, 9, VioletPalette.vermilion)
            case 3:
                tri(CGPoint(x: cx - 6 * f, y: cy - 30), CGPoint(x: cx - 30, y: cy + 16), CGPoint(x: cx + 30, y: cy + 16), VioletPalette.heroDark)
                line(cx - 28, cy + 29, cx + 28, cy + 29, 5.5, VioletPalette.vermilion)
            case 4:
                rrect(CGRect(x: cx - 30, y: cy - 30, width: 60, height: 60), 14, VioletPalette.openBg)
                arc(cx - 18 * f, cy + 18, 34, 5.5, f > 0 ? 0 : .pi * 0.5, f > 0 ? .pi * 0.5 : .pi, VioletPalette.heroDark)
                circle(cx - 14 * f, cy + 14, 8, VioletPalette.vermilion)
            default:
                rrect(CGRect(x: cx - 14 - 14 * f, y: cy - 10, width: 38, height: 38), 8, VioletPalette.heroDark)
                circle(cx + 12 * f, cy - 12, 17, VioletPalette.cardWhite)
                circle(cx + 12 * f, cy - 12, 13, VioletPalette.vermilion)
            }
        }
    }
}

/// The shelf's keys, as pills: dark for the plain action.
struct VioletEditorialButtonStyle: ButtonStyle {
    enum Variant { case secondary, primary }
    var variant: Variant = .secondary
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        Pill(kind: variant == .primary ? .dark : .plain, height: compact ? 24 : 28).makeBody(configuration: configuration)
    }
}
