import Common
import SwiftUI

struct DesktopWallpaper: View {
    var body: some View {
        LinearGradient(colors: [Color.indigo, Color.blue, Color.purple, Color.indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                GeometryReader { proxy in
                    Path { path in
                        let size = proxy.size
                        path.move(to: CGPoint(x: 0, y: size.height * 0.9))
                        path.addQuadCurve(to: CGPoint(x: size.width, y: 0), control: CGPoint(x: size.width * 0.7, y: size.height * 0.62))
                        path.addLine(to: CGPoint(x: size.width, y: size.height))
                        path.addLine(to: CGPoint(x: 0, y: size.height))
                    }.fill(.indigo.opacity(0.65))
                }
            }
    }
}

struct DesktopPreview: View {
    let doc: ConfigDocument
    let target: GapTarget
    let aspect: CGFloat
    let editingBorder: Bool
    let floating: Bool
    let highlighted: GapKind?

    var body: some View {
        DesktopWallpaper()
            .overlay {
                Canvas { context, size in
                    let layout = PreviewGeometry(size: size, doc: doc, target: target)
                    let scale = layout.scale
                    let border = doc.previewBorder
                    context.fill(Path(CGRect(origin: .zero, size: CGSize(width: size.width, height: layout.menuHeight))), with: .color(.black.opacity(0.35)))
                    for x in [14, 46, 106, 162, 219, 905, 960, 1013] {
                        let bar = CGRect(x: CGFloat(x) * scale, y: 8 * scale, width: (x == 14 ? 11 : 38) * scale, height: 8 * scale)
                        context.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(.white.opacity(0.75)))
                    }
                    func window(_ rect: CGRect, _ artwork: Artwork, focused: Bool = false) {
                        var ctx = context
                        let shape = Path(roundedRect: rect, cornerRadius: 13 * scale)
                        ctx.addFilter(.shadow(color: .black.opacity(0.25), radius: 3, y: 1))
                        ctx.fill(shape, with: .color(artwork == .code ? Color(red: 0.12, green: 0.13, blue: 0.2) : .white))
                        var content = context
                        content.clip(to: shape)
                        content.translateBy(x: rect.minX, y: rect.minY)
                        content.scaleBy(x: scale, y: scale)
                        draw(artwork, in: content, width: rect.width / scale, height: rect.height / scale)
                        if focused && border.isEnabled {
                            // Magnify fine strokes in the border editor so 1, 2 and 3 pt remain distinguishable.
                            let thickness = CGFloat(border.width)
                            let line = editingBorder ? min(thickness, 3 + thickness * scale) : max(1, thickness * scale)
                            let color = artwork == .floating ? border.floatingColor ?? border.color : border.color
                            let path = Path(roundedRect: rect.insetBy(dx: -line / 2, dy: -line / 2), cornerRadius: CGFloat(border.radius) * scale + line / 2)
                            context.stroke(path, with: .color(Color(color)), lineWidth: line)
                        }
                    }
                    guard scale > 0 else { return }
                    window(layout.upper, .code)
                    window(layout.lower, .player)
                    window(layout.main, .notes, focused: !floating)
                    if floating {
                        window(CGRect(origin: .zero, size: size).insetBy(dx: size.width * 0.27, dy: size.height * 0.28), .floating, focused: true)
                    }
                    if let highlighted {
                        for side in highlighted.sides {
                            guard var region = layout.regions[side] else { continue }
                            region.size.width = max(1, region.width)
                            region.size.height = max(1, region.height)
                            context.fill(Path(region), with: .color(.yellow.opacity(0.88)))
                        }
                        if let region = layout.regions[highlighted.sides[0]] {
                            let anchor = CGPoint(x: min(max(region.midX, 29), size.width - 29), y: min(max(region.midY, 17), size.height - 17))
                            let label = CGRect(x: anchor.x - 24, y: anchor.y - 10, width: 48, height: 20)
                            context.fill(Path(roundedRect: label, cornerRadius: 6), with: .color(.black.opacity(0.88)))
                            context.draw(Text("\(doc.gapValue(highlighted, target)) pt").font(.caption.weight(.medium)).foregroundColor(.white), at: anchor)
                        }
                    }
                }
            }
            .aspectRatio(aspect, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 10))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel("Desktop preview")
            .accessibilityValue(GapSide.allCases.map { "\($0.title): \(doc.gapValue(.side($0), target)) pt" }.joined(separator: ", "))
    }

    private enum Artwork { case notes, code, player, floating }

    // Draw directly into the small preview. None of the miniature windows participates in layout or hit testing.
    nonisolated private func draw(_ artwork: Artwork, in ctx: GraphicsContext, width: CGFloat, height: CGFloat) {
        let ink = Color(red: 0.26, green: 0.29, blue: 0.42)
        func block(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: Color, _ radius: CGFloat = 5) {
            let rect = CGRect(x: x, y: y, width: max(0, w), height: max(0, h))
            ctx.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(color))
        }
        func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ color: Color) {
            ctx.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)), with: .color(color))
        }
        block(0, 0, width, 42, .gray.opacity(0.11), 0)
        for (i, color) in [Color.red, .yellow, .green].enumerated() { dot(22 + CGFloat(i * 21), 21, 6, color) }
        block(width - 46, 15, 24, 12, .gray.opacity(0.25))
        let inner = width - 64
        switch artwork {
            case .notes:
                let scene = CGRect(x: 32, y: 74, width: inner, height: height * 0.29)
                var sky = ctx
                sky.clip(to: Path(roundedRect: scene, cornerRadius: 12))
                let gradient = Gradient(colors: [.indigo, Color(red: 1, green: 0.7, blue: 0.65), .orange])
                sky.fill(Path(scene), with: .linearGradient(gradient, startPoint: scene.origin, endPoint: CGPoint(x: scene.minX, y: scene.maxY)))
                let sun = CGRect(x: width * 0.62, y: scene.midY - 40, width: 75, height: 75)
                sky.fill(Path(ellipseIn: sun), with: .color(.white.opacity(0.85)))
                for (index, color) in [Color.indigo.opacity(0.4), .indigo, ink].enumerated() {
                    var ridge = Path()
                    ridge.move(to: CGPoint(x: scene.minX, y: scene.maxY))
                    for i in 0 ... 12 {
                        let position = CGFloat(i) / 12
                        let slope = 0.6 - abs(position - 0.56) * 0.62 + CGFloat(index) * 0.15
                        let y = scene.minY + scene.height * (slope + sin(CGFloat(i * 17 + index)) * 0.07)
                        ridge.addLine(to: CGPoint(x: scene.minX + position * inner, y: y))
                    }
                    ridge.addLine(to: CGPoint(x: scene.maxX, y: scene.maxY))
                    sky.fill(ridge, with: .color(color))
                }
                block(32, scene.maxY + 35, inner * 0.56, 19, ink, 9)
                for (i, fraction) in [0.97, 0.8, 0.9].enumerated() {
                    block(32, scene.maxY + 80 + CGFloat(i * 25), inner * fraction, 11, ink.opacity(0.19))
                    let y = scene.maxY + 181 + CGFloat(i * 40)
                    block(32, y, 20, 20, .indigo.opacity(i == 2 ? 0.15 : 0.6))
                    block(69, y + 5, inner * (fraction - 0.3), 11, ink.opacity(0.32))
                }
            case .code:
                let colors = [Color.purple, .cyan, .orange, .mint, .gray]
                for i in 0 ..< 8 {
                    let y = 65 + CGFloat(i) * (height - 80) / 8
                    block(23, y, 12, 10, .white.opacity(0.25))
                    var x: CGFloat = 60 + CGFloat(min(i, 7 - i)) * 24
                    for j in 0 ..< (i == 7 ? 1 : 3) {
                        let length = CGFloat(32 + (i * 31 + j * 53) % 84)
                        block(x, y, length, 10, colors[(i + j) % colors.count])
                        x += length + 11
                    }
                }
            case .player:
                let side = min(142, height * 0.5)
                block(32, 72, side, side, ink, 12)
                var cover = ctx
                cover.translateBy(x: 32 + side / 2, y: 72 + side / 2)
                for i in 0 ..< 14 {
                    cover.rotate(by: .degrees(13))
                    let ring = CGRect(x: -side * 0.38, y: -side * 0.2, width: side * 0.76, height: side * 0.4)
                    cover.stroke(Path(ellipseIn: ring), with: .color(i % 3 == 0 ? .orange : .white.opacity(0.72)), lineWidth: 2)
                }
                block(64 + side, 84, inner * 0.45, 16, ink)
                block(64 + side, 118, inner * 0.3, 11, ink.opacity(0.22))
                for (i, name) in ["backward.fill", "play.circle.fill", "forward.fill"].enumerated() {
                    let icon = Image(systemName: name)
                    ctx.draw(Text(icon).foregroundColor(ink).font(.system(size: i == 1 ? 48 : 24)), at: CGPoint(x: 80 + side + CGFloat(i * 70), y: 182))
                }
                block(32, height - 52, inner, 7, ink.opacity(0.18))
                block(32, height - 52, inner * 0.43, 7, .indigo)
                dot(32 + inner * 0.43, height - 48, 8, .indigo)
            case .floating:
                for i in 0 ..< 3 {
                    let y = 90 + CGFloat(i * 54)
                    dot(56, y, 13, [.mint, .indigo, .orange][i])
                    block(88, y - 7, inner * [0.52, 0.68, 0.4][i], 14, ink.opacity(0.24))
                }
        }
    }
}
