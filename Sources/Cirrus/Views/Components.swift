import SwiftUI

// Editorial system: black on white, square edges, sentence case, no shadows.
// Hierarchy comes from size, weight and the light-display / mono contrast — never grey text.

enum Ink {
    static let black = Color.black
    static let paper = Color.white
}

enum Typo {
    static func display(_ size: CGFloat) -> Font { .system(size: size, weight: .light) }
    static func text(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
    static func mono(_ size: CGFloat = 10.5) -> Font { .system(size: size, weight: .regular, design: .monospaced) }
}

/// A one-pixel black rule.
struct Rule: View {
    var body: some View { Rectangle().fill(Ink.black).frame(height: 1) }
}

/// Cirrus mark: a flat-bottomed geometric cloud — two half discs standing on a bar.
struct CirrusMarkShape: Shape {
    func path(in r: CGRect) -> Path {
        let s = r.width / 24
        func halfDisc(cx: CGFloat, cy: CGFloat, radius: CGFloat) -> Path {
            let circle = Path(ellipseIn: CGRect(x: r.minX + (cx - radius) * s, y: r.minY + (cy - radius) * s,
                                                width: 2 * radius * s, height: 2 * radius * s))
            let top = Path(CGRect(x: r.minX + (cx - radius) * s, y: r.minY + (cy - radius) * s,
                                  width: 2 * radius * s, height: radius * s))
            return circle.intersection(top)
        }
        let bar = Path(CGRect(x: r.minX, y: r.minY + 10 * s, width: 24 * s, height: 6 * s))
        return bar
            .union(halfDisc(cx: 6, cy: 10, radius: 6))
            .union(halfDisc(cx: 15, cy: 10, radius: 9))
    }
}

struct CirrusMark: View {
    var width: CGFloat = 22
    var body: some View {
        CirrusMarkShape().fill(Ink.black).frame(width: width, height: width * 16 / 24)
    }
}

/// Quarter disc with its corner at bottom-left — the hour glyph for a completed backup.
struct QuarterDisc: Shape {
    func path(in r: CGRect) -> Path {
        let side = min(r.width, r.height)
        let square = CGRect(x: r.minX, y: r.maxY - side, width: side, height: side)
        let circle = Path(ellipseIn: CGRect(x: square.minX - side, y: square.minY, width: 2 * side, height: 2 * side))
        return circle.intersection(Path(square))
    }
}

struct HourGlyph: View {
    let state: HourBucket.State

    var body: some View {
        ZStack {
            switch state {
            case .ok:
                QuarterDisc().fill(Ink.black)
            case .warning:
                QuarterDisc().stroke(Ink.black, lineWidth: 1)
            case .running:
                Rectangle().strokeBorder(Ink.black, lineWidth: 1)
                Rectangle().fill(Ink.black).padding(3.5)
            case .none:
                Rectangle().strokeBorder(Ink.black, lineWidth: 0.5)
            }
        }
        .frame(width: 11, height: 11)
    }
}

/// Progress as a black bar inside a black outline.
struct RuleBar: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().strokeBorder(Ink.black, lineWidth: 1)
                Rectangle()
                    .fill(Ink.black)
                    .frame(width: geo.size.width * (fraction ?? 0))
                    .animation(.easeInOut(duration: 0.6), value: fraction)
            }
        }
        .frame(height: 10)
    }
}

/// Rectangular outlined button: label left, arrow right. Black text only.
struct FrameButtonStyle: ButtonStyle {
    var emphasized = false
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        FrameBody(configuration: configuration, emphasized: emphasized, compact: compact)
    }

    private struct FrameBody: View {
        let configuration: Configuration
        let emphasized: Bool
        let compact: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            HStack(spacing: 10) {
                configuration.label.lineLimit(1)
                if !compact { Spacer(minLength: 0) }
                Text("→")
            }
            .font(Typo.text(compact ? 12 : 13, emphasized ? .medium : .regular))
            .foregroundStyle(Ink.black)
            .padding(.horizontal, compact ? 10 : 12)
            .frame(height: compact ? 28 : 38)
            .frame(maxWidth: compact ? nil : .infinity)
            .background(Rectangle().fill(configuration.isPressed ? Ink.black.opacity(0.08) : Ink.paper))
            .overlay(
                Rectangle().strokeBorder(Ink.black, style: StrokeStyle(
                    lineWidth: (emphasized || hovering) ? 1.5 : 1,
                    dash: isEnabled ? [] : [3, 3]))
            )
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
        }
    }
}

/// Plain text button with an underline on hover, for secondary actions like "Eject".
struct TextLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TextLinkBody(configuration: configuration)
    }

    private struct TextLinkBody: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(Typo.mono(10.5))
                .foregroundStyle(Ink.black)
                .underline(hovering || configuration.isPressed)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}
