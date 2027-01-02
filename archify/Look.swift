//
//  Look.swift
//  archify
//

import SwiftUI

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double(hex >> 16 & 255) / 255,
            green: Double(hex >> 8 & 255) / 255,
            blue: Double(hex & 255) / 255,
            opacity: opacity
        )
    }
}

/// One color of the pyramid, as light falls on it. Each kind of space
/// keeps its color everywhere in the app.
struct ArchifyTone: Equatable {
    let top: Color
    let left: Color
    let right: Color

    /// Apps.
    static let blue = ArchifyTone(top: Color(hex: 0x8FD8FF), left: Color(hex: 0x3E9BFF), right: Color(hex: 0x1E5FE0))
    /// The person's own files.
    static let amber = ArchifyTone(top: Color(hex: 0xFFDDA6), left: Color(hex: 0xFFA347), right: Color(hex: 0xD06A1B))
    /// What developer tools make.
    static let violet = ArchifyTone(top: Color(hex: 0xCFC4FF), left: Color(hex: 0x8E7BFF), right: Color(hex: 0x5743CC))
    /// The person's files, made smaller without deleting any.
    static let teal = ArchifyTone(top: Color(hex: 0xA4F2DC), left: Color(hex: 0x35C7A6), right: Color(hex: 0x14856F))
    /// What removed apps leave behind.
    static let rose = ArchifyTone(top: Color(hex: 0xFFC9D2), left: Color(hex: 0xF7748D), right: Color(hex: 0xBE3F5E))
    /// macOS, and everything else that isn't the person's to change.
    static let slate = ArchifyTone(top: Color(hex: 0xD5DDEC), left: Color(hex: 0x95A2BC), right: Color(hex: 0x5B6886))
}

/// Numbers SwiftUI can animate together.
struct AnimatableNumbers: VectorArithmetic {
    var values: [Double]

    static let zero = AnimatableNumbers(values: [])

    static func + (lhs: Self, rhs: Self) -> Self { combine(lhs, rhs, +) }
    static func - (lhs: Self, rhs: Self) -> Self { combine(lhs, rhs, -) }
    mutating func scale(by factor: Double) { values = values.map { $0 * factor } }
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }

    private static func combine(_ lhs: Self, _ rhs: Self, _ operation: (Double, Double) -> Double) -> Self {
        AnimatableNumbers(values: (0..<max(lhs.values.count, rhs.values.count)).map {
            operation($0 < lhs.values.count ? lhs.values[$0] : 0, $0 < rhs.values.count ? rhs.values[$0] : 0)
        })
    }
}

/// Archify's pyramid: a layer for each kind of space, as thick as its share.
struct ArchifyPyramid: View, Animatable {
    struct Layer: Equatable {
        let tone: ArchifyTone
        /// Its size. A layer without any isn't drawn.
        var share: Double
        /// 0 is clear glass, 1 is its full color.
        var color: Double = 1
    }

    private let tones: [ArchifyTone]
    /// Shares, then colors, then how far apart the layers are, then the scale.
    private var numbers: AnimatableNumbers
    /// The layer to point out; the others fade.
    private let focus: Int?
    private let hasGlow: Bool
    @Environment(\.colorScheme) private var colorScheme

    init(_ layers: [Layer], spread: Double = 1, scale: Double = 1, focus: Int? = nil, hasGlow: Bool = true) {
        tones = layers.map(\.tone)
        numbers = AnimatableNumbers(values: layers.map(\.share) + layers.map(\.color) + [spread, scale])
        self.focus = focus
        self.hasGlow = hasGlow
    }

    /// The small pyramid beside a page's title.
    init(tone: ArchifyTone) {
        self.init(Array(repeating: Layer(tone: tone, share: 1), count: 3), spread: 0.9, hasGlow: false)
    }

    var animatableData: AnimatableNumbers {
        get { numbers }
        set { numbers = newValue }
    }

    var body: some View {
        Canvas { context, size in draw(in: context, size: size) }
            .accessibilityHidden(true)
    }

    private func draw(in context: GraphicsContext, size: CGSize) {
        let count = tones.count
        guard numbers.values.count == count * 2 + 2 else { return }
        let shares = numbers.values[0..<count].map { max($0, 0) }
        let colors = numbers.values[count..<count * 2].map { min(max($0, 0), 1) }
        let spread = numbers.values[count * 2]
        let total = shares.reduce(0, +)
        guard total > 0 else { return }

        let unit = min(size.width / 2.2, size.height / 2.15) * numbers.values[count * 2 + 1]
        let base = 0.56 * unit, height = 1.28 * unit
        // Thin layers stay thick enough to see, and shrink away as they empty.
        let thickness = shares.map { share -> Double in
            let part = share / total
            // Less than this is the end of an animation.
            return part < 0.0005 ? 0 : max(part, 0.11 * min(part / 0.002, 1))
        }
        let scale = height / thickness.reduce(0, +)
        let gaps = thickness.map { 0.085 * unit * spread * min($0 / 0.11, 1) }
        let tallest = height + gaps.dropFirst().reduce(0, +)
        let origin = CGPoint(x: size.width / 2, y: size.height / 2 + tallest / 2 - 0.12 * unit)

        func point(_ x: Double, _ y: Double, _ z: Double) -> CGPoint {
            CGPoint(x: origin.x + (x - y) * 0.94, y: origin.y + (x + y) * 0.42 - z)
        }
        func shape(_ points: [CGPoint]) -> Path {
            Path { path in
                path.addLines(points)
                path.closeSubpath()
            }
        }

        if hasGlow, let first = shares.firstIndex(where: { $0 > 0 }) {
            var glow = context
            glow.addFilter(.blur(radius: 0.12 * unit))
            glow.fill(
                Path(ellipseIn: CGRect(x: origin.x - base * 1.25, y: origin.y - base * 0.35, width: base * 2.5, height: base)),
                with: .color((colors[first] > 0.5 ? tones[first].left : ArchifyTone.blue.left).opacity(0.4))
            )
        }

        let glass = colorScheme == .dark
            ? [Color(hex: 0xDDEBFF, opacity: 0.55), Color(hex: 0x7FA6DD, opacity: 0.38)]
            : [Color(hex: 0xBBD6F8, opacity: 0.9), Color(hex: 0x6D9FE3, opacity: 0.75)]
        var z = 0.0, lift = 0.0, isLowest = true
        let rounding = StrokeStyle(lineWidth: 0.022 * unit, lineJoin: .round)
        for index in 0..<count where thickness[index] > 0 {
            let low = z, high = z + thickness[index] * scale
            z = high
            let gap = isLowest ? 0 : gaps[index]
            lift += gap
            let wide = base * (1 - low / height), narrow = base * max(1 - high / height, 0)
            let back = point(-narrow, -narrow, high + lift), right = point(narrow, -narrow, high + lift)
            let front = point(narrow, narrow, high + lift), left = point(-narrow, narrow, high + lift)
            let lowRight = point(wide, -wide, low + lift), lowFront = point(wide, wide, low + lift)
            let lowLeft = point(-wide, wide, low + lift)

            var layer = context
            layer.opacity = focus == nil || focus == index ? 1 : 0.35

            func fill(_ path: Path, _ from: Color, _ to: Color, _ start: CGPoint, _ end: CGPoint) {
                func paint(_ colors: [Color], _ opacity: Double) {
                    guard opacity > 0 else { return }
                    let shading = GraphicsContext.Shading.linearGradient(Gradient(colors: colors), startPoint: start, endPoint: end)
                    var part = layer
                    part.opacity *= opacity
                    part.fill(path, with: shading)
                    part.stroke(path, with: shading, style: rounding)
                }
                paint(glass, 1 - colors[index])
                paint([from, to], colors[index])
            }

            // The shadow it drops on the layer below.
            if gap > 0 {
                var shadow = layer
                shadow.addFilter(.blur(radius: 0.03 * unit))
                shadow.fill(
                    shape([(-wide, -wide), (wide, -wide), (wide, wide), (-wide, wide)].map { point($0.0, $0.1, low + lift - gap) }),
                    with: .color(Color(hex: 0x04102A, opacity: 0.34 * min(spread, 1)))
                )
            }
            isLowest = false

            let tone = tones[index]
            fill(shape([left, front, lowFront, lowLeft]), tone.top.opacity(0.95), tone.left, left, lowFront)
            fill(shape([right, front, lowFront, lowRight]), tone.left, tone.right, right, lowFront)
            if narrow > 0.01 {
                fill(shape([back, right, front, left]), tone.top, tone.left.opacity(0.9), back, front)
            }

            // Light caught by the edges.
            let line = StrokeStyle(lineWidth: max(0.008 * unit, 0.5), lineCap: .round, lineJoin: .round)
            layer.stroke(Path { $0.addLines([left, front, right]) }, with: .color(.white.opacity(0.75)), style: line)
            layer.stroke(
                Path { $0.addLines([front, lowFront]) },
                with: .linearGradient(Gradient(colors: [.white.opacity(0.6), .white.opacity(0.05)]), startPoint: front, endPoint: lowFront),
                style: line
            )
        }
    }
}

/// What every page sits on.
struct ArchifyBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        ZStack {
            LinearGradient(
                colors: isDark ? [Color(hex: 0x14213F), Color(hex: 0x0A1020)] : [Color(hex: 0xF6FAFF), Color(hex: 0xDDE8F6)],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [Color(hex: 0x3E8EFF, opacity: isDark ? 0.2 : 0.14), .clear],
                center: UnitPoint(x: 0.35, y: 0.5),
                startRadius: 10,
                endRadius: 560
            )
        }
        .ignoresSafeArea()
    }
}

/// A plain surface in the backdrop's colors, for bars that content
/// scrolls under.
struct ArchifyBarBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Color(hex: colorScheme == .dark ? 0x0D152B : 0xE3ECF8).ignoresSafeArea()
    }
}

/// A size as a headline, such as "38.9 GB". It counts instead of jumping.
struct ArchifyBigSize: View, Animatable {
    private var bytes: Double
    private let size: CGFloat

    init(_ bytes: UInt64, size: CGFloat = 58) {
        self.bytes = Double(bytes)
        self.size = size
    }

    var animatableData: Double {
        get { bytes }
        set { bytes = newValue }
    }

    var body: some View {
        let parts = FootprintFormat.size(UInt64(min(max(bytes, 0), Double(Int64.max)))).split(separator: " ", maxSplits: 1).map(String.init)
        HStack(alignment: .firstTextBaseline, spacing: size * 0.14) {
            Text(parts.first ?? "0")
                .font(.system(size: size, weight: .bold))
                .monospacedDigit()
            Text(parts.count > 1 ? parts[1] : "")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .archifyWide()
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(parts.joined(separator: " "))
    }
}

/// The one main action of a screen.
struct ArchifyMainButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .frame(height: 42)
            .background(shape.fill(LinearGradient(colors: [Color(hex: 0x2C73E8), Color(hex: 0x1C5AD0)], startPoint: .top, endPoint: .bottom)))
            .overlay(shape.strokeBorder(.white.opacity(0.22)))
            .brightness(configuration.isPressed ? -0.08 : 0)
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(shape)
    }
}

extension View {
    /// The wide letters of Archify's headlines, where macOS has them.
    @ViewBuilder
    func archifyWide() -> some View {
        if #available(macOS 13.0, *) {
            fontWidth(.expanded)
        } else {
            self
        }
    }

    /// Lets the backdrop show through a list or table.
    @ViewBuilder
    func archifyClearList() -> some View {
        if #available(macOS 13.0, *) {
            scrollContentBackground(.hidden)
        } else {
            self
        }
    }
}
