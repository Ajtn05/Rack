import DesignSystem
import SwiftUI

/// The analyzer's own header accessory — the mode-selector chips — as a
/// standalone type so `RackScreen` can measure its real rendered width
/// without instantiating the rest of the panel, which reads the poll-rate
/// meters this file's own header comment already documents avoiding a
/// second subscription to.
struct AnalyzerModeSelector: View {
    let engine: EngineController

    var body: some View {
        SelectorRow(
            items: engine.analyzerModeItems,
            selection: [engine.analyzerMode.rawValue],
            mode: .exclusive,
            size: .compact
        ) { engine.selectAnalyzerMode(id: $0) }
    }
}

struct AnalyzerPanel: View {
    let engine: EngineController

    var body: some View {
        RackUnit("Analyzer", status: engine.isDisplayIdle ? "IDLE" : nil) {
            AnalyzerModeSelector(engine: engine)
        } content: {
            VStack(spacing: engine.theme.metrics.controlSpacing) {
                VFDPlate {
                    VStack(spacing: engine.theme.metrics.tightSpacing) {
                        AnalyzerDisplayView(engine: engine)
                        Rectangle()
                            .fill(engine.theme.colors.panelBorder)
                            .frame(height: 1)
                        AnalyzerPeakStripView(engine: engine)
                        AnalyzerPhaseStripView(engine: engine)
                    }
                    // Preserve the display's layout while the plate is asleep.
                    .opacity(engine.isDisplayIdle ? 0 : 1)
                    .overlay {
                        if engine.isDisplayIdle { AnalyzerPlaceholder(text: "STANDBY") }
                    }
                }

                SelectorRow(
                    items: [
                        SelectorRow.Item(
                            id: "standby", label: "Standby",
                            isEnabled: engine.status.isRunning
                        )
                    ],
                    selection: engine.isDisplayIdle ? ["standby"] : [],
                    mode: .multiple,
                    size: .compact
                ) { _ in engine.toggleDisplayIdle() }
            }
        }
    }
}

private struct AnalyzerDisplayView: View {
    let engine: EngineController

    private static let vuWarningThreshold = VUMeter.position(forDecibels: VUMeter.referenceDecibels)

    var body: some View {
        switch engine.analyzerMode {
        case .spectrum:
            AnalyzerSpectrumView(engine: engine)
        case .vu:
            HStack(spacing: engine.theme.metrics.controlSpacing) {
                NeedleMeter(
                    position: engine.vuLeft.position,
                    warningThreshold: Self.vuWarningThreshold,
                    caption: "L",
                    isDimmed: engine.isMonitorDimmed
                )
                .frame(maxWidth: .infinity)
                .help("Average (VU) level, left channel.")
                NeedleMeter(
                    position: engine.vuRight.position,
                    warningThreshold: Self.vuWarningThreshold,
                    caption: "R",
                    isDimmed: engine.isMonitorDimmed
                )
                .frame(maxWidth: .infinity)
                .help("Average (VU) level, right channel.")
            }
        case .pulse:
            NeedleMeter(
                position: engine.beatPulsePosition,
                warningThreshold: 0.7,
                marks: [
                    NeedleMeter.Mark(position: 0, label: "0"),
                    NeedleMeter.Mark(position: 0.5, label: nil, isMajor: false),
                    NeedleMeter.Mark(position: 1, label: "HIT")
                ],
                caption: "PULSE",
                isDimmed: engine.isMonitorDimmed
            )
            .frame(maxWidth: .infinity)
            .help("Beat pulse. Snaps on a detected bass onset and decays back down.")
        case .response:
            AnalyzerResponseOverlayView(engine: engine, showsScale: true)
                .help("The equalizer's combined frequency response.")
        case .overlay:
            AnalyzerSpectrumView(engine: engine, overlaysResponse: true)
        case .goniometer:
            let points = engine.goniometerPoints
            if points.isEmpty {
                AnalyzerPlaceholder(text: engine.noSignalText)
            } else {
                Goniometer(points: points, isDimmed: engine.isMonitorDimmed)
                    .help("Stereo image shape. A vertical line is mono; a wide circle is wide stereo.")
            }
        case .oscilloscope:
            let points = engine.oscilloscopePoints
            if points.isEmpty {
                AnalyzerPlaceholder(text: engine.noSignalText)
            } else {
                ResponseCurve(
                    points: points,
                    range: -1...1,
                    isDimmed: engine.isMonitorDimmed,
                    isOverlay: true
                )
                .help("The waveform over the last window of audio.")
            }
        case .off:
            AnalyzerPlaceholder(text: "ANALYZER OFF")
        }
    }
}

private struct AnalyzerSpectrumView: View {
    let engine: EngineController
    var overlaysResponse = false

    var body: some View {
        let bands = engine.spectrumBands
        if bands.isEmpty {
            AnalyzerPlaceholder(text: engine.noSignalText)
        } else {
            ZStack {
                SpectrumBars(bands: bands, isDimmed: engine.isMonitorDimmed, drawsPlate: false)
                if overlaysResponse {
                    AnalyzerResponseOverlayView(engine: engine)
                }
            }
            .help(
                overlaysResponse
                    ? "The frequency spectrum, with the equalizer's response traced over it."
                    : "Real-time frequency spectrum."
            )
        }
    }
}

private struct AnalyzerResponseOverlayView: View {
    let engine: EngineController
    var showsScale = false

    var body: some View {
        ResponseCurve(
            points: engine.responseCurve,
            range: engine.responseRange,
            gridlines: showsScale ? engine.responseGridlines : [],
            rules: showsScale ? engine.responseRules : [],
            isDimmed: engine.isMonitorDimmed,
            isOverlay: true
        )
    }
}

private struct AnalyzerPeakStripView: View {
    let engine: EngineController

    var body: some View {
        HStack(spacing: engine.theme.metrics.controlSpacing) {
            LevelMeter(
                channels: [
                    LevelMeter.Channel(
                        label: "L", position: engine.meterLeft.position,
                        hold: engine.meterLeft.holdPosition
                    ),
                    LevelMeter.Channel(
                        label: "R", position: engine.meterRight.position,
                        hold: engine.meterRight.holdPosition
                    )
                ],
                isDimmed: engine.isMonitorDimmed
            )
            .frame(maxWidth: .infinity)
            .help("Left/right peak level, in dB.")

            LabelledReadout("Peak", Readout(engine.peakDisplay, unit: "dB", characterCount: 6))
        }
    }
}

private struct AnalyzerPhaseStripView: View {
    let engine: EngineController

    var body: some View {
        HStack(spacing: engine.theme.metrics.controlSpacing) {
            PhaseMeter(position: engine.correlation.position, isDimmed: engine.isMonitorDimmed)
                .frame(maxWidth: .infinity)
                .help(
                    "Stereo phase correlation. +1 is fully in phase, "
                        + "−1 is fully out of phase and will cancel in mono."
                )

            LabelledReadout("Phase", Readout(engine.correlationDisplay, characterCount: 6))
        }
    }
}

private struct AnalyzerPlaceholder: View {
    @Environment(\.theme) private var theme
    let text: String

    var body: some View {
        Text(text)
            .font(theme.typography.caption)
            .foregroundStyle(theme.colors.labelSecondary)
            .frame(maxWidth: .infinity, minHeight: theme.metrics.graphHeight)
    }
}

private extension EngineController {
    var noSignalText: String { status.isRunning ? "LISTENING…" : "NO SIGNAL" }
    var isMonitorDimmed: Bool { isAnalyzerDimmed || isDisplayIdle }
}
