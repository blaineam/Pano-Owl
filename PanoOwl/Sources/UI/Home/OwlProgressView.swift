import SwiftUI

/// Owl-themed progress indicator: an owl whose eyes scan side to side (as if
/// looking around a panorama) inside a sweeping 360° capture ring. Pure SwiftUI
/// Canvas + TimelineView so it animates continuously regardless of stitch
/// progress, and tints with the Pano Owl palette.
struct OwlProgressView: View {
    var fraction: Double
    var stage: String

    var body: some View {
        VStack(spacing: 22) {
            TimelineView(.animation) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                Canvas { ctx, size in
                    let c = CGPoint(x: size.width / 2, y: size.height / 2)
                    let r = min(size.width, size.height) / 2

                    // Sweeping 360° capture ring.
                    let sweep = Angle(degrees: (t * 90).truncatingRemainder(dividingBy: 360))
                    var ring = Path()
                    ring.addArc(center: c, radius: r * 0.92,
                                startAngle: sweep, endAngle: sweep + .degrees(80), clockwise: false)
                    ctx.stroke(ring, with: .linearGradient(
                        Gradient(colors: [PanoTheme.accent.opacity(0), PanoTheme.accent]),
                        startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)),
                        style: StrokeStyle(lineWidth: r * 0.06, lineCap: .round))
                    var track = Path()
                    track.addArc(center: c, radius: r * 0.92, startAngle: .zero, endAngle: .degrees(360), clockwise: false)
                    ctx.stroke(track, with: .color(PanoTheme.accent.opacity(0.12)), lineWidth: r * 0.06)

                    // Owl body.
                    let bodyRect = CGRect(x: c.x - r * 0.6, y: c.y - r * 0.55, width: r * 1.2, height: r * 1.25)
                    ctx.fill(Path(roundedRect: bodyRect, cornerRadius: r * 0.55),
                             with: .linearGradient(Gradient(colors: [PanoTheme.accent, PanoTheme.accent.opacity(0.6)]),
                                                   startPoint: CGPoint(x: c.x, y: bodyRect.minY),
                                                   endPoint: CGPoint(x: c.x, y: bodyRect.maxY)))

                    // Ear tufts.
                    for sign in [-1.0, 1.0] {
                        var tuft = Path()
                        let ex = c.x + CGFloat(sign) * r * 0.38
                        tuft.move(to: CGPoint(x: ex - r * 0.12, y: bodyRect.minY + r * 0.05))
                        tuft.addLine(to: CGPoint(x: ex + r * 0.12, y: bodyRect.minY + r * 0.05))
                        tuft.addLine(to: CGPoint(x: ex, y: bodyRect.minY - r * 0.22))
                        tuft.closeSubpath()
                        ctx.fill(tuft, with: .color(PanoTheme.accent))
                    }

                    // Eyes — pupils scan horizontally (owl looking across the pano).
                    let scan = CGFloat(sin(t * 2.2)) * r * 0.07
                    let blink = (sin(t * 1.3) > 0.97) ? 0.25 : 1.0   // occasional blink
                    let eyeR = r * 0.26, eyeY = c.y - r * 0.05
                    for sign in [-1.0, 1.0] {
                        let ex = c.x + CGFloat(sign) * r * 0.3
                        ctx.fill(Path(ellipseIn: CGRect(x: ex - eyeR, y: eyeY - eyeR * CGFloat(blink),
                                                        width: eyeR * 2, height: eyeR * 2 * CGFloat(blink))),
                                 with: .color(.white))
                        let pr = eyeR * 0.5
                        ctx.fill(Path(ellipseIn: CGRect(x: ex - pr + scan, y: eyeY - pr * CGFloat(blink),
                                                        width: pr * 2, height: pr * 2 * CGFloat(blink))),
                                 with: .color(Color(red: 0.1, green: 0.07, blue: 0.18)))
                    }

                    // Beak.
                    var beak = Path()
                    beak.move(to: CGPoint(x: c.x - r * 0.08, y: eyeY + eyeR * 0.9))
                    beak.addLine(to: CGPoint(x: c.x + r * 0.08, y: eyeY + eyeR * 0.9))
                    beak.addLine(to: CGPoint(x: c.x, y: eyeY + eyeR * 1.5))
                    beak.closeSubpath()
                    ctx.fill(beak, with: .color(Color(red: 1.0, green: 0.72, blue: 0.3)))
                }
                .frame(width: 150, height: 150)
            }

            VStack(spacing: 10) {
                ProgressView(value: max(0.02, fraction)).progressViewStyle(.linear).frame(maxWidth: 240)
                Text(stage.capitalized).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}

#Preview {
    OwlProgressView(fraction: 0.4, stage: "Warping frame 3/8").preferredColorScheme(.dark)
}
