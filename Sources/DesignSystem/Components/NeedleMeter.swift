import SwiftUI

/// A moving-coil meter: a lit face, a printed scale, a needle, and optionally
/// a pane of glass over the whole thing.
///
/// Like every component here it takes a number already reduced to the units it
/// draws in — `position` is 0…1 across the scale, and whatever produced it
/// (ballistics, a transform, a survey) is not this file's business. Nothing
/// below names a decibel or a VU.
///
/// **The needle casts a shadow onto the face, and the face is lit from the
/// window's own light source.** That is the detail that makes a drawn meter
/// read as a physical instrument rather than as a dial illustration: the
/// needle is a thin piece of metal sitting a millimetre above the printed
/// card, and at any real light angle it throws a visible offset shadow.
public struct NeedleMeter: View {
    @Environment(\.theme) private var theme
    @Environment(\.rackReduceTransparency) private var reduceTransparency

    /// Where the needle points, 0 at the left end of the scale and 1 at the
    /// right.
    private let position: Double

    /// Where the warning region begins, in the same 0…1 space. Above this the
    /// scale is printed in `meterZoneWarning`.
    private let warningThreshold: Double

    /// Legends printed on the face, each with its own 0…1 position.
    private let marks: [Mark]

    private let caption: String?

    /// True when the reading behind this needle is not to be trusted — the
    /// engine is off, or the display has gone idle. The needle and scale draw
    /// in `controlIdle` instead of their usual inks, the same treatment
    /// `SpectrumBars` gives its bars for the same reason.
    private let isDimmed: Bool

    public struct Mark: Equatable, Sendable {
        public let position: Double
        public let label: String?
        /// A long tick is one worth reading against; a short one is there to
        /// be counted.
        public let isMajor: Bool

        public init(position: Double, label: String? = nil, isMajor: Bool = true) {
            self.position = position
            self.label = label
            self.isMajor = isMajor
        }
    }

    public init(
        position: Double,
        warningThreshold: Double = 0.75,
        marks: [Mark] = NeedleMeter.vuMarks,
        caption: String? = nil,
        isDimmed: Bool = false
    ) {
        self.position = position
        self.warningThreshold = warningThreshold
        self.marks = marks
        self.caption = caption
        self.isDimmed = isDimmed
    }

    /// The classic VU legend: −20 to +3, with the numbered marks a real face
    /// carries and unnumbered ticks between them.
    public static let vuMarks: [Mark] = [
        Mark(position: 0.00, label: "−20"),
        Mark(position: 0.13, label: nil, isMajor: false),
        Mark(position: 0.26, label: "−10"),
        Mark(position: 0.38, label: nil, isMajor: false),
        Mark(position: 0.50, label: "−5"),
        Mark(position: 0.62, label: nil, isMajor: false),
        Mark(position: 0.75, label: "0"),
        Mark(position: 0.87, label: nil, isMajor: false),
        Mark(position: 1.00, label: "+3")
    ]

    /// A gain-reduction legend: 0 dB rests at the right, exactly like a real
    /// compressor's meter, and the needle swings left as reduction deepens
    /// — the mirror image of `vuMarks`' "louder is further right", because
    /// what this face reports is the opposite kind of thing. Evenly spaced,
    /// unlike `vuMarks`: a compressor's meter has no reason to compress its
    /// own scale, only the signal.
    public static let gainReductionMarks: [Mark] = [
        Mark(position: 0.00, label: "−20"),
        Mark(position: 0.25, label: "−15"),
        Mark(position: 0.50, label: "−10"),
        Mark(position: 0.75, label: "−5"),
        Mark(position: 1.00, label: "0")
    ]

    /// The needle sweeps this many degrees, centred on vertical. A real VU
    /// movement travels about 90°; much more reads as a speedometer.
    fileprivate static let sweepDegrees: Double = 84

    fileprivate static func angleFor(_ value: Double) -> Double {
        let clamped = min(max(value, 0), 1)
        return -sweepDegrees / 2 + clamped * sweepDegrees
    }

    public var body: some View {
        GeometryReader { proxy in
            let size = proxy.size

            ZStack {
                NeedleFaceView(
                    size: size,
                    marks: marks,
                    warningThreshold: warningThreshold,
                    caption: caption,
                    isDimmed: isDimmed,
                    themeID: theme.id,
                    isLight: theme.chrome.isLight,
                    reduceTransparency: reduceTransparency
                )
                .equatable()

                Canvas(opaque: false) { context, canvasSize in
                    drawNeedle(in: context, size: canvasSize)
                }

                if let glass = theme.meterGlass, !reduceTransparency {
                    MaterialSurface(glass)
                        .allowsHitTesting(false)
                }
            }
            // A meter is set *into* the panel, so its bevel is normally
            // `.inset` — the theme says which, this only asks.
            .bevelled(
                RoundedRectangle(cornerRadius: theme.chrome.cornerRadius),
                theme.displayBevel
            )
            .clipShape(RoundedRectangle(cornerRadius: theme.chrome.cornerRadius))
        }
        .frame(height: theme.metrics.graphHeight)
        // The ballistics upstream are the only smoothing wanted; SwiftUI
        // adding its own on top of a thirty-per-second update reads as lag.
        .animation(nil, value: position)
    }

    // MARK: - Needle

    private func drawNeedle(in context: GraphicsContext, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }

        // The pivot sits below the face's bottom edge, which is what puts
        // the needle's arc across the top of the scale the way a real
        // movement does.
        let pivot = CGPoint(x: size.width / 2, y: size.height * 1.06)
        let length = size.height * 0.86
        let radians = Self.angleFor(position) * .pi / 180

        // Tapered: wide at the pivot, fine at the tip, the way a balanced
        // pointer is made.
        let baseWidth = length * 0.06
        let tipWidth = baseWidth * 0.28

        var baseNeedle = Path()
        baseNeedle.move(to: CGPoint(x: -tipWidth / 2, y: -length))
        baseNeedle.addLine(to: CGPoint(x: tipWidth / 2, y: -length))
        baseNeedle.addLine(to: CGPoint(x: baseWidth / 2, y: 0))
        baseNeedle.addLine(to: CGPoint(x: -baseWidth / 2, y: 0))
        baseNeedle.closeSubpath()

        if !reduceTransparency {
            let lighting = theme.lighting
            let strength = lighting.shadowStrength
            if strength > 0 {
                // The needle floats a millimetre or so above the card. That
                // height is what the shadow's offset and spread come from, so
                // the shadow agrees with every other lit thing in the window.
                let float = length * 0.035
                let offset = lighting.shadowOffset(forHeight: float)
                let spread = max(lighting.shadowRadius(forHeight: float) * 0.5, 0.5)
                let shadowTransform = CGAffineTransform(
                    translationX: pivot.x + offset.width,
                    y: pivot.y + offset.height
                ).rotated(by: radians)
                let shadowPath = baseNeedle.applying(shadowTransform)
                let shadowColor = theme.colors.panelShadow

                // Layered translucent strokes + core fill approximate a soft
                // cast shadow in Canvas without a live Gaussian blur pass.
                context.stroke(
                    shadowPath,
                    with: .color(shadowColor.opacity(strength * 0.18)),
                    style: StrokeStyle(lineWidth: spread * 2.0, lineCap: .round, lineJoin: .round)
                )
                context.stroke(
                    shadowPath,
                    with: .color(shadowColor.opacity(strength * 0.30)),
                    style: StrokeStyle(lineWidth: spread, lineCap: .round, lineJoin: .round)
                )
                context.fill(shadowPath, with: .color(shadowColor.opacity(strength * 0.52)))
            }
        }

        let needleColor = isDimmed ? theme.colors.controlIdle : theme.colors.meterNeedle
        let needleTransform = CGAffineTransform(translationX: pivot.x, y: pivot.y)
            .rotated(by: radians)
        context.fill(baseNeedle.applying(needleTransform), with: .color(needleColor))

        // The hub the needle is pinned through.
        let hubDiameter = length * 0.10
        let hubRect = CGRect(
            x: pivot.x - hubDiameter / 2,
            y: pivot.y - hubDiameter / 2,
            width: hubDiameter,
            height: hubDiameter
        )
        context.fill(Path(ellipseIn: hubRect), with: .color(needleColor))
    }
}

/// Static meter face: background material, printed arc ticks, numeric scale
/// labels, and optional caption. Keyed via `Equatable` so 30 Hz needle updates
/// never re-evaluate or re-diff the face.
private struct NeedleFaceView: View, Equatable {
    @Environment(\.theme) private var theme

    let size: CGSize
    let marks: [NeedleMeter.Mark]
    let warningThreshold: Double
    let caption: String?
    let isDimmed: Bool
    let themeID: String
    let isLight: Bool
    let reduceTransparency: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.size == rhs.size
            && lhs.marks == rhs.marks
            && lhs.warningThreshold == rhs.warningThreshold
            && lhs.caption == rhs.caption
            && lhs.isDimmed == rhs.isDimmed
            && lhs.themeID == rhs.themeID
            && lhs.isLight == rhs.isLight
            && lhs.reduceTransparency == rhs.reduceTransparency
    }

    var body: some View {
        let pivot = CGPoint(x: size.width / 2, y: size.height * 1.06)
        let radius = size.height * 0.86

        ZStack {
            MaterialSurface(theme.meterFaceMaterial)

            Canvas(opaque: false) { context, canvasSize in
                drawTicks(in: context, size: canvasSize)
            }

            ForEach(marks.indices, id: \.self) { index in
                let mark = marks[index]
                if let label = mark.label {
                    let angle = NeedleMeter.angleFor(mark.position)
                    let isWarning = mark.position >= warningThreshold
                    let ink =
                        isDimmed
                        ? theme.colors.controlIdle
                        : (isWarning ? theme.colors.meterZoneWarning : theme.colors.meterScale)
                    let tickLength = size.height * (mark.isMajor ? 0.12 : 0.07)

                    // Placed by direct trigonometry rather than
                    // `.offset(...).rotationEffect(angle)` the way the tick
                    // is: double rotation around the same anchor cancels out.
                    let labelRadius = radius - tickLength - size.height * 0.10
                    let radians = angle * .pi / 180
                    let labelPoint = CGPoint(
                        x: pivot.x + labelRadius * sin(radians),
                        y: pivot.y - labelRadius * cos(radians)
                    )
                    Text(label)
                        .font(theme.typography.caption)
                        .foregroundStyle(ink)
                        .lineLimit(1)
                        .fixedSize()
                        .position(labelPoint)
                }
            }

            if let caption {
                Text(caption)
                    .font(theme.typography.caption)
                    .foregroundStyle(isDimmed ? theme.colors.controlIdle : theme.colors.meterScale)
                    .position(x: size.width / 2, y: size.height * 0.62)
            }
        }
    }

    private func drawTicks(in context: GraphicsContext, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }

        let pivot = CGPoint(x: size.width / 2, y: size.height * 1.06)
        let radius = size.height * 0.86
        let tickWidth = max(size.width * 0.006, 1)

        var normalTicks = Path()
        var warningTicks = Path()

        for mark in marks {
            let angle = NeedleMeter.angleFor(mark.position)
            let radians = angle * .pi / 180
            let tickLength = size.height * (mark.isMajor ? 0.12 : 0.07)
            let rect = CGRect(
                x: -tickWidth / 2,
                y: -radius,
                width: tickWidth,
                height: tickLength
            )
            let tick = Path(roundedRect: rect, cornerRadius: tickWidth / 2)
            let transform = CGAffineTransform(translationX: pivot.x, y: pivot.y)
                .rotated(by: radians)

            if mark.position >= warningThreshold {
                warningTicks.addPath(tick, transform: transform)
            } else {
                normalTicks.addPath(tick, transform: transform)
            }
        }

        if isDimmed {
            var allTicks = normalTicks
            allTicks.addPath(warningTicks)
            if !allTicks.isEmpty {
                context.fill(allTicks, with: .color(theme.colors.controlIdle))
            }
        } else {
            if !normalTicks.isEmpty {
                context.fill(normalTicks, with: .color(theme.colors.meterScale))
            }
            if !warningTicks.isEmpty {
                context.fill(warningTicks, with: .color(theme.colors.meterZoneWarning))
            }
        }
    }
}

/// Rendered under every registered theme, so a new skin shows up here
/// without anyone writing a preview for it.
///
/// `PreviewProvider` rather than the `#Preview` macro: that macro needs a
/// plugin that ships inside Xcode, and this package must build with Command
/// Line Tools alone.
struct NeedleMeter_Previews: PreviewProvider {
    static var previews: some View {
        ThemeGallery {
            // At rest, mid-scale, and pinned — the three positions a meter
            // has to stay legible at.
            NeedleMeter(position: 0, caption: "VU").frame(width: 200)
            NeedleMeter(position: 0.6, caption: "VU").frame(width: 200)
            NeedleMeter(position: 1, caption: "VU").frame(width: 200)
        }
    }
}
