import SwiftUI

enum Theme {
    static let gold = Color(red: 0.894, green: 0.737, blue: 0.443)
    static let goldDeep = Color(red: 0.66, green: 0.50, blue: 0.24)
    static let parchment = Color(red: 0.953, green: 0.929, blue: 0.886)
    static let muted = Color(red: 0.62, green: 0.65, blue: 0.74)
    static let night = Color(red: 0.035, green: 0.047, blue: 0.094)
    static let card = Color.white.opacity(0.055)
    static let hairline = gold.opacity(0.22)

    static func display(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }
}

/// Marble backdrop with a soft vignette and drifting gold dust.
struct MarbleBackground: View {
    var dust = true

    var body: some View {
        ZStack {
            Theme.night
            // Overlay on a flexible Color so the image's own size never widens the layout.
            Color.clear.overlay { Image("Marble").resizable().scaledToFill().opacity(0.9) }.clipped()
            LinearGradient(colors: [Theme.night.opacity(0.15), Theme.night.opacity(0.75)], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Theme.gold.opacity(0.10), .clear], center: .init(x: 0.5, y: 0.28), startRadius: 0, endRadius: 420)
            if dust { GoldDust() }
        }
        .ignoresSafeArea()
    }
}

/// Slow-floating specks of gold, drawn on a Canvas so they cost almost nothing.
struct GoldDust: View {
    private struct Speck { var x, y, r, speed, phase: Double }
    private let specks: [Speck] = (0..<38).map { i in
        var g = SystemRandomNumberGenerator()
        _ = i
        return Speck(x: .random(in: 0...1, using: &g), y: .random(in: 0...1, using: &g),
                     r: .random(in: 0.6...2.0, using: &g), speed: .random(in: 0.004...0.016, using: &g),
                     phase: .random(in: 0...(2 * .pi), using: &g))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
            Canvas { context, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                for s in specks {
                    let y = (s.y - t * s.speed).truncatingRemainder(dividingBy: 1)
                    let yy = (y < 0 ? y + 1 : y) * size.height
                    let xx = s.x * size.width + sin(t * 0.3 + s.phase) * 12
                    let alpha = 0.25 + 0.35 * (0.5 + 0.5 * sin(t * 0.8 + s.phase))
                    let rect = CGRect(x: xx, y: yy, width: s.r * 2, height: s.r * 2)
                    context.fill(Path(ellipseIn: rect), with: .color(Theme.gold.opacity(alpha)))
                }
            }
        }
        .allowsHitTesting(false)
        .blendMode(.screen)
    }
}

struct CardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial.opacity(0.35), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
    }
}

extension View {
    func card() -> some View { modifier(CardStyle()) }
}

/// Gold ring showing progress toward the target level.
struct ProgressRing: View {
    var progress: Double
    var size: CGFloat = 44

    var body: some View {
        ZStack {
            Circle().stroke(Theme.gold.opacity(0.15), lineWidth: 3.5)
            Circle()
                .trim(from: 0, to: max(0.001, progress))
                .stroke(AngularGradient(colors: [Theme.goldDeep, Theme.gold, Theme.parchment], center: .center),
                        style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int((progress * 100).rounded()))")
                .font(.system(size: size * 0.3, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.parchment)
        }
        .frame(width: size, height: size)
    }
}

struct PhaseChip: View {
    var phase: CoursePhase

    var body: some View {
        Text(phase.label.uppercased())
            .font(.system(size: 10, weight: .bold))
            .tracking(1.2)
            .foregroundStyle(phase == .complete ? Theme.night : Theme.gold)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(phase == .complete ? Theme.gold : Theme.gold.opacity(0.12), in: Capsule())
    }
}
