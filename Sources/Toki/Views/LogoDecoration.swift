import SwiftUI

enum LogoDecoration: CaseIterable {
    case newYearLights
    case santaHat

    static func visible(isEnabled: Bool, isDebugMode: Bool, on date: Date, timeZone: TimeZone) -> [LogoDecoration] {
        guard isEnabled else { return [] }
        guard !isDebugMode else { return allCases }
        return active(on: date, timeZone: timeZone)
    }

    static func active(on date: Date, timeZone: TimeZone) -> [LogoDecoration] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let month = calendar.component(.month, from: date)
        let day = calendar.component(.day, from: date)

        switch (month, day) {
        case (12, 23...28): return [.santaHat]
        case (12, 29): return [.newYearLights, .santaHat]
        case (12, 30...31), (1, 1...2): return [.newYearLights]
        default: return []
        }
    }
}

struct LogoDecorationOverlay: View {
    let decorations: [LogoDecoration]
    let isTwinkling: Bool
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            ForEach(decorations, id: \.self) { decoration in
                switch decoration {
                case .newYearLights:
                    NewYearLights(size: size, isTwinkling: isTwinkling && !reduceMotion)
                case .santaHat:
                    SantaHat(size: size * 0.68)
                        .rotationEffect(.degrees(-20))
                        .offset(x: size * -0.32, y: size * -0.5)
                }
            }
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct SantaHat: View {
    let size: CGFloat

    private static let red = Color(red: 0.87, green: 0.17, blue: 0.19)
    private static let darkRed = Color(red: 0.66, green: 0.09, blue: 0.13)
    private static let fur = Color(red: 0.98, green: 0.97, blue: 0.95)

    var body: some View {
        ZStack {
            SantaHatCone()
                .fill(LinearGradient(colors: [Self.red, Self.darkRed], startPoint: .topTrailing, endPoint: .bottomLeading))
            Capsule()
                .fill(Self.fur)
                .frame(width: size * 0.92, height: size * 0.22)
                .offset(y: size * 0.27)
            Circle()
                .fill(Self.fur)
                .frame(width: size * 0.24, height: size * 0.24)
                .offset(x: size * -0.41, y: size * 0.02)
        }
        .frame(width: size, height: size * 0.8)
        .shadow(color: .black.opacity(0.35), radius: size * 0.04, y: size * 0.03)
    }
}

private struct SantaHatCone: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
        }

        var path = Path()
        path.move(to: point(0.88, 0.84))
        path.addCurve(to: point(0.44, 0.04), control1: point(0.86, 0.46), control2: point(0.68, 0.06))
        path.addCurve(to: point(0.06, 0.50), control1: point(0.24, 0.02), control2: point(0.10, 0.20))
        path.addCurve(to: point(0.12, 0.84), control1: point(0.14, 0.52), control2: point(0.14, 0.66))
        path.closeSubpath()
        return path
    }
}

struct NewYearLights: View {
    let size: CGFloat
    let isTwinkling: Bool

    static let twinkleInterval: TimeInterval = 0.8
    private static let bulbCount = 12
    private static let colors = [
        Color(red: 1.00, green: 0.80, blue: 0.30),
        Color(red: 1.00, green: 0.36, blue: 0.42),
        Color(red: 0.33, green: 0.85, blue: 0.55),
        Color(red: 0.36, green: 0.68, blue: 1.00)
    ]

    static func isBulbDimmed(_ index: Int, at date: Date, isTwinkling: Bool) -> Bool {
        guard isTwinkling else { return false }
        let step = Int(date.timeIntervalSinceReferenceDate / twinkleInterval)
        return (index + step).isMultiple(of: 2)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: Self.twinkleInterval, paused: !isTwinkling)) { context in
            lights(at: context.date)
        }
        .frame(width: size, height: size)
    }

    private func lights(at date: Date) -> some View {
        let wire = RoundedRectangle(cornerRadius: size * 0.286, style: .continuous)
            .path(in: CGRect(x: 0, y: 0, width: size, height: size))

        return ZStack {
            wire.stroke(Color(red: 0.20, green: 0.42, blue: 0.30), lineWidth: size * 0.03)
            ForEach(0..<Self.bulbCount, id: \.self) { index in
                let color = Self.colors[index % Self.colors.count]
                let fraction = (CGFloat(index) + 0.5) / CGFloat(Self.bulbCount)
                let isDimmed = Self.isBulbDimmed(index, at: date, isTwinkling: isTwinkling)
                Circle()
                    .fill(color)
                    .frame(width: size * 0.12, height: size * 0.12)
                    .shadow(color: color.opacity(0.9), radius: size * 0.07)
                    .opacity(isDimmed ? 0.3 : 1)
                    .animation(.easeInOut(duration: Self.twinkleInterval * 0.6), value: isDimmed)
                    .position(wire.trimmedPath(from: 0, to: fraction).currentPoint ?? .zero)
            }
        }
    }
}
