import Darwin
import Foundation

/// The combined magnitude response of the whole signal chain.
///
/// What the amplifier's curve display draws: the two tone shelves, the ten
/// equalizer bands, the two boost shelves, and the preamp trim, summed into
/// one line. It is evaluated from `DSPChain.sections` — the same description
/// the audio thread's block is compiled from — so the curve on screen cannot
/// claim a shape the filters are not producing.
///
/// A value, not a service: constructed from parameters, then asked for
/// magnitudes. Nothing here is realtime, and nothing here should ever be called
/// from an IOProc — every method below is `pow`, `sin` and `cos`.
///
/// It is cheap enough to rebuild whenever a control moves and far too expensive
/// to rebuild per frame: fourteen sections at 120 points is about seventeen
/// hundred evaluations. Callers cache it against the parameters, which is the
/// whole reason it is a value they can hold.
public struct FrequencyResponse: Equatable, Sendable {
    /// The rate the sections were designed at, and the rate they are evaluated
    /// at. Both must be the same one or the curve describes a different filter
    /// from the one running.
    public let sampleRate: Double

    /// A flat offset applied across the whole curve: the preamp trim.
    ///
    /// Volume is deliberately *not* part of this. It is an attenuator rather
    /// than a shape, and folding up to 48 dB of it into a plot a few tens of
    /// decibels tall would drag the curve off the bottom of the display the
    /// moment anyone turned it down. Volume still reaches the curve where it
    /// genuinely changes the response — through the boost contour, whose
    /// depth tracks how far the control has attenuated.
    public let offsetDecibels: Double

    /// The designed cascade, in `DSPChain.sections` order.
    ///
    /// Module-internal rather than private so `DSPBlock.compile` can install
    /// these directly instead of calling `DSPChain.sections` a second time for
    /// the same parameters. Not public: outside AudioCore a response is a
    /// curve, and a caller that wants coefficients wants `DSPChain`.
    let sections: [BiquadCoefficients]
    private let activeSections: [BiquadCoefficients]

    /// Used when there is no running engine to ask for a rate.
    ///
    /// The curve is drawn dimmed in that state, but it is still drawn — a panel
    /// that goes blank when the power is off tells you less than one that shows
    /// what it would do.
    public static let nominalSampleRate: Double = 48_000

    /// Where a non-finite result is pinned, far below any plot range.
    ///
    /// None of the shapes this chain uses can reach zero magnitude, so this is
    /// unreachable in practice. It exists so that a curve can never carry a
    /// value a drawing layer cannot turn into a coordinate.
    public static let floorDecibels: Double = -120

    public init(
        parameters: DSPParameters,
        sampleRate: Double = FrequencyResponse.nominalSampleRate
    ) {
        self.init(normalised: parameters.normalised(), sampleRate: sampleRate)
    }

    init(normalised parameters: DSPParameters, sampleRate: Double) {
        let rate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : Self.nominalSampleRate
        self.init(
            sections: DSPChain.sections(forNormalised: parameters, sampleRate: rate),
            offsetDecibels: parameters.preampDecibels,
            sampleRate: rate
        )
    }

    /// Reuse previously designed sections when only part of the EQ changed.
    init(sections: [BiquadCoefficients], offsetDecibels: Double, sampleRate: Double) {
        self.sampleRate = sampleRate
        self.offsetDecibels = offsetDecibels
        self.sections = sections
        activeSections = sections.filter { $0 != .identity }
    }

    /// Magnitude at each frequency, in decibels. One output per input, in order.
    ///
    /// Sections cascade, so their decibel responses add — which is the whole
    /// reason a graphic equalizer can be drawn as a single line at all.
    public func magnitudeResponse(at frequencies: [Double]) -> [Double] {
        guard !activeSections.isEmpty else {
            return Array(repeating: offsetDecibels, count: frequencies.count)
        }
        if frequencies == Self.peakSweepFrequencies {
            return Self.sweepCache.table(for: sampleRate).map(decibels(at:))
        }
        return frequencies.map { decibels(at: Trig(frequency: $0, sampleRate: sampleRate)) }
    }

    private func decibels(at trig: Trig) -> Double {
        let squared = squaredMagnitude(at: trig)
        guard squared > 0 else { return Self.floorDecibels }
        let decibels = offsetDecibels + 10 * log10(squared)
        return decibels.isFinite ? decibels : Self.floorDecibels
    }

    private func squaredMagnitude(at trig: Trig) -> Double {
        // Squared magnitudes multiply across the cascade. Take a single
        // logarithm of the combined product and omit the square roots:
        // 20·log₁₀(∏|H|) = 10·log₁₀(∏|H|²).
        var product = 1.0
        for section in activeSections {
            product *= section.squaredMagnitude(
                cos1: trig.cos1, cos2: trig.cos2, sin1: trig.sin1, sin2: trig.sin2
            )
        }
        return product
    }

    private struct Trig: Sendable {
        let cos1: Double
        let cos2: Double
        let sin1: Double
        let sin2: Double

        init(frequency: Double, sampleRate: Double) {
            // Pin just below Nyquist so the curve flattens at the edge of
            // the design range.
            let ceiling = sampleRate / 2 * 0.999
            let w = 2 * .pi * min(max(frequency, 0), ceiling) / sampleRate
            var sine = 0.0
            var cosine = 0.0
            Darwin.__sincos(w, &sine, &cosine)
            cos1 = cosine
            cos2 = cosine * cosine - sine * sine
            sin1 = sine
            sin2 = 2 * sine * cosine
        }
    }

    /// Only accessed off the audio thread. All dictionary accesses are locked.
    private final class SweepCache: @unchecked Sendable {
        private let lock = NSLock()
        private var tables: [Double: [Trig]] = [:]

        func table(for sampleRate: Double) -> [Trig] {
            lock.lock()
            defer { lock.unlock() }
            if let table = tables[sampleRate] { return table }
            let table = FrequencyResponse.peakSweepFrequencies.map {
                Trig(frequency: $0, sampleRate: sampleRate)
            }
            tables[sampleRate] = table
            return table
        }
    }

    private static let sweepCache = SweepCache()

    // MARK: - Headroom

    /// How many points the peak search sweeps. Coarser than the on-screen
    /// curve would need to be is not the goal here — reusing the same count
    /// the curve itself is drawn from is: what headroom compensation
    /// subtracts should never disagree with the peak the curve on screen
    /// appears to reach.
    private static let peakSweepPointCount = 120

    /// The sweep's own axis, built once.
    ///
    /// It depends on nothing but three constants, and rebuilding it costs 120
    /// `pow` calls — which is not much next to the sweep itself, but this runs
    /// on every parameter publication and the answer is the same every time.
    /// A `static let` is initialised exactly once and thread-safely, which is
    /// the whole of what is needed here.
    private static let peakSweepFrequencies: [Double] = logSpacedFrequencies(
        count: peakSweepPointCount
    )

    /// Highest point the combined filter response reaches, excluding the
    /// preamp trim — a flat offset the listener sets on purpose, not
    /// something Boost's headroom compensation should be fighting.
    ///
    /// What `DSPParameters.headroomCompensationDecibels(sampleRate:)`
    /// subtracts from the output stage so that raising Boost, or any shelf
    /// or band that reinforces it, can never raise the level leaving the
    /// engine.
    public var maximumGainDecibels: Double {
        guard !activeSections.isEmpty else { return 0 }
        var maxSquared = 0.0
        var sawInvalidMagnitude = false
        for trig in Self.sweepCache.table(for: sampleRate) {
            let squared = squaredMagnitude(at: trig)
            if squared > 0, squared.isFinite {
                maxSquared = max(maxSquared, squared)
            } else {
                sawInvalidMagnitude = true
            }
        }
        let floor = Self.floorDecibels - offsetDecibels
        guard maxSquared > 0 else { return floor }
        let peak = 10 * log10(maxSquared)
        return sawInvalidMagnitude ? max(peak, floor) : peak
    }

    /// `headroomCompensationDecibels` for a response already built.
    ///
    /// The same number `DSPParameters.headroomCompensationDecibels(sampleRate:)`
    /// returns, for a caller that has a `FrequencyResponse` in hand — which
    /// both hot callers do. Going through the `DSPParameters` entry point
    /// there builds a second, identical `FrequencyResponse` and sweeps it a
    /// second time, and that duplicate sweep was the single most expensive
    /// thing on the parameter-publish path.
    ///
    /// - Parameter isEnabled: `DSPParameters.isHeadroomCompensationEnabled`.
    ///   Taken as an argument rather than read here because a response does not
    ///   carry the parameters it was built from.
    public func headroomCompensationDecibels(isEnabled: Bool) -> Double {
        guard isEnabled else { return 0 }
        return max(0, maximumGainDecibels)
    }

    /// Sample the display curve and reuse its peak when it uses the same
    /// frequencies as the headroom sweep.
    public func sampleCurveAndHeadroom(
        frequencies: [Double],
        isHeadroomEnabled: Bool
    ) -> (magnitudesDecibels: [Double], headroomDecibels: Double) {
        let magnitudes = magnitudeResponse(at: frequencies)
        guard isHeadroomEnabled else { return (magnitudes, 0) }
        let peak = frequencies == Self.peakSweepFrequencies
            ? (magnitudes.max() ?? offsetDecibels) - offsetDecibels
            : maximumGainDecibels
        return (magnitudes, max(0, peak))
    }

    // MARK: - The axis
    //
    // Hearing is logarithmic in frequency — the distance from 100 Hz to 200 Hz
    // is the same musical distance as 1 kHz to 2 kHz — so a response curve on a
    // linear axis squeezes nine tenths of what anyone can hear into the left
    // fifth of the plot. Both helpers below exist so that the layer doing the
    // drawing never has to know that.

    /// The lowest frequency worth plotting, and the highest.
    public static let lowestPlottedFrequency: Double = 20
    public static let highestPlottedFrequency: Double = 20_000

    /// `count` frequencies spaced evenly on a logarithmic axis.
    public static func logSpacedFrequencies(
        count: Int,
        from lowest: Double = FrequencyResponse.lowestPlottedFrequency,
        to highest: Double = FrequencyResponse.highestPlottedFrequency
    ) -> [Double] {
        guard count > 1, lowest > 0, highest > lowest else { return [] }
        let low = log10(lowest)
        let high = log10(highest)
        return (0..<count).map { index in
            pow(10, low + (high - low) * Double(index) / Double(count - 1))
        }
    }

    /// Where `frequency` sits on that axis, 0 at the left edge and 1 at the
    /// right. Outside the range it keeps going, so a caller can decide whether
    /// to clamp or to drop the point.
    public static func axisPosition(
        of frequency: Double,
        from lowest: Double = FrequencyResponse.lowestPlottedFrequency,
        to highest: Double = FrequencyResponse.highestPlottedFrequency
    ) -> Double {
        guard frequency > 0, lowest > 0, highest > lowest else { return 0 }
        return (log10(frequency) - log10(lowest)) / (log10(highest) - log10(lowest))
    }
}

// MARK: - Headroom compensation

extension DSPParameters {
    /// What Boost's headroom compensation subtracts from the output stage, in
    /// decibels.
    ///
    /// Bass boost is the most common cause of clipping in a chain like this
    /// one, so rather than trust the user to ride the preamp trim by hand,
    /// the output stage looks at the combined response of every shaping
    /// section — the tone shelves, the graphic EQ, and the boost shelves —
    /// and cuts by whatever its highest point is. Raising Boost, or any
    /// other control, can then never raise the level that leaves the engine;
    /// it can only spend headroom that was already there.
    ///
    /// Zero when defeated, or when the combined response never rises above
    /// unity — there is nothing positive left to compensate for.
    ///
    /// Off the audio thread only: building a `FrequencyResponse` calls `pow`,
    /// `sin` and `cos`.
    public func headroomCompensationDecibels(sampleRate: Double) -> Double {
        guard isHeadroomCompensationEnabled else { return 0 }
        let response = FrequencyResponse(parameters: self, sampleRate: sampleRate)
        return response.headroomCompensationDecibels(isEnabled: true)
    }
}
