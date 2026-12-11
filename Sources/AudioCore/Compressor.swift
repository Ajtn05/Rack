import CoreAudio
import Darwin
import RackRealtime

/// A feedforward, stereo-linked compressor.
///
/// Stereo-linked because the detector reads `max(|left|, |right|)`, not each
/// channel on its own: a compressor that reacted to each channel
/// independently would pull the two apart under an off-centre signal and
/// audibly shift the stereo image every time it engaged — exactly the
/// problem `rackProcessWidth` exists downstream to shape on purpose, not one
/// this stage should introduce by accident.
///
/// The gain curve runs in the log (dB) domain, the way every real
/// compressor's does — a ratio is a slope in dB, not a linear one — which
/// uses `log10f`/`powf` on samples that need compression. That is a real cost next to the
/// multiply-only stages elsewhere in this chain, but it is not an
/// allocation, a lock or anything else `AUDIO.md` actually forbids, and
/// there is no way to compute a compression curve honestly without it.
public enum Compressor {
    public static let thresholdRangeDecibels: ClosedRange<Double> = -48...0
    public static let ratioRange: ClosedRange<Double> = 1...20
    public static let attackRangeMilliseconds: ClosedRange<Double> = 0.1...200
    public static let releaseRangeMilliseconds: ClosedRange<Double> = 10...2000
    public static let makeupRangeDecibels: ClosedRange<Double> = 0...24

    /// Soft-knee width in dB, centred on the threshold. Fixed rather than a
    /// user control — narrow enough that the ratio still reads as what the
    /// knob says once well above threshold, wide enough that the onset of
    /// compression is a curve rather than a corner, which is what keeps a
    /// vocal riding right at the threshold from sounding like it is
    /// chattering on and off.
    public static let kneeDecibels: Float = 6

    /// Below this the detector reads as silence rather than a very large
    /// negative number — the same floor `PeakMeter.floorDecibels` exists
    /// for, on the input side instead of the display side.
    public static let floorDecibels: Float = -96
    static let linearFloor: Float = Float(pow(10.0, Double(floorDecibels) / 20))

    /// Gain reduction below this, in dB, is treated as none at all — the point
    /// at which `rackProcessCompressor` snaps its released envelope to zero and
    /// stops running once the unit is otherwise a no-op. Far below audibility
    /// (a 0.00001 dB gain step), and below the resolution of the reduction
    /// meter, so nothing downstream can tell the snap from the asymptote it
    /// replaces.
    static let reductionSilenceThreshold: Float = 1e-5

    /// One-pole coefficient for an attack or a release time — the same
    /// exponential-ramp shape `DSPRenderState.smoothingCoefficient` and
    /// `Reverb.crossfadeCoefficient` use, just parameterised by whichever of
    /// the two times is asked for. Attack and release differ only in *which*
    /// time reaches this function, never in the formula itself.
    public static func timeCoefficient(milliseconds: Double, sampleRate: Double) -> Float {
        guard sampleRate > 0, milliseconds > 0 else { return 1 }
        return Float(1 - exp(-1 / (milliseconds / 1000 * sampleRate)))
    }
}

// MARK: - Compiled coefficients

/// One setting, fully designed for a specific sample rate. Plain old data —
/// what `rackProcessCompressor` reads every sample, never what it computes.
struct CompressorCoefficients {
    var thresholdDecibels: Float = 0

    /// 1 when disabled — the fixed point of the gain-reduction formula
    /// below at which every detector level produces zero reduction, the
    /// same "fold the enable switch into the coefficients so the realtime
    /// path needs no separate bypass branch" trick `ReverbCoefficients` and
    /// `DelayCoefficients` already use for their own `isEnabled`.
    var ratio: Float = 1
    var slope: Float = 0
    var lowerKneeLinear: Float = 0
    var constantMakeupGain: Float = 1

    var attackCoefficient: Float = 1
    var releaseCoefficient: Float = 1

    /// Also zeroed when disabled, for the same reason: a disabled
    /// compressor must be a true no-op, not a unity-gain-reduction unit
    /// that still adds makeup gain.
    var makeupDecibels: Float = 0

    /// Design a setting for `sampleRate`. Off the audio thread only.
    static func compile(
        thresholdDecibels: Double,
        ratio: Double,
        attackMilliseconds: Double,
        releaseMilliseconds: Double,
        makeupDecibels: Double,
        isEnabled: Bool,
        sampleRate: Double
    ) -> CompressorCoefficients {
        var coefficients = CompressorCoefficients()
        let threshold = min(
            max(thresholdDecibels, Compressor.thresholdRangeDecibels.lowerBound),
            Compressor.thresholdRangeDecibels.upperBound
        )
        let ratio = isEnabled
            ? min(max(ratio, Compressor.ratioRange.lowerBound), Compressor.ratioRange.upperBound)
            : 1
        coefficients.thresholdDecibels = Float(threshold)
        coefficients.ratio = Float(ratio)
        coefficients.slope = ratio > 1.0001 ? Float(1 - 1 / ratio) : 0
        // Leave room for the rounding in the Float detector near the knee.
        let lowerKnee = threshold - Double(Compressor.kneeDecibels) / 2 - 0.05
        coefficients.lowerKneeLinear = Float(pow(10, lowerKnee / 20))
        coefficients.attackCoefficient = Compressor.timeCoefficient(
            milliseconds: min(max(attackMilliseconds, Compressor.attackRangeMilliseconds.lowerBound),
                               Compressor.attackRangeMilliseconds.upperBound),
            sampleRate: sampleRate
        )
        coefficients.releaseCoefficient = Compressor.timeCoefficient(
            milliseconds: min(max(releaseMilliseconds, Compressor.releaseRangeMilliseconds.lowerBound),
                               Compressor.releaseRangeMilliseconds.upperBound),
            sampleRate: sampleRate
        )
        let makeup = isEnabled ? min(max(makeupDecibels, 0), Compressor.makeupRangeDecibels.upperBound) : 0
        coefficients.makeupDecibels = Float(makeup)
        coefficients.constantMakeupGain = Float(pow(10, makeup / 20))
        return coefficients
    }
}

// MARK: - Realtime

/// Realtime. The static transfer curve's implied gain reduction, in dB, for
/// one instantaneous detector reading — the *target* `rackProcessCompressor`
/// chases via the attack/release coefficients, not what it applies directly.
/// A compressor with no envelope smoothing would react to a single loud
/// sample rather than a genuine rise in level, and would sound like
/// distortion rather than compression.
///
/// The standard soft-knee formula (Giannoulis, Massberg & Reiss, "Digital
/// Dynamic Range Compressor Design", 2012): a parabola of width
/// `Compressor.kneeDecibels` blends between "no reduction" below the knee
/// and the straight `1 − 1/ratio` slope above it, so the onset of
/// compression is a curve rather than a corner. Always ≥ 0, since `ratio`
/// never goes below 1.
@inline(__always)
func rackCompressorTargetReduction(
    detectorDecibels: Float,
    coefficients: CompressorCoefficients
) -> Float {
    let knee = Compressor.kneeDecibels
    let overshoot = detectorDecibels - coefficients.thresholdDecibels
    let slope = coefficients.slope
    guard slope != 0 else { return 0 }

    if 2 * overshoot < -knee {
        return 0
    } else if 2 * abs(overshoot) <= knee {
        let x = overshoot + knee / 2
        return slope * (x * x) / (2 * knee)
    } else {
        return overshoot * slope
    }
}

/// Compresses the fully-filtered, fully-gained signal `rackProcess` just
/// produced — after tone and volume have shaped the signal, before the
/// Sound Field Processor adds anything to it. Compressing a reverb or echo
/// tail rather than the dry signal driving them pumps in a way no real
/// compressor placed ahead of a send effect ever would.
///
/// Bypass is handled once by `rackApplyChain`, for the same reason it always
/// was: a fault in parameter compilation must never mean silence, and the
/// panic path must never depend on this pass having run.
@inline(__always)
func rackProcessCompressor(
    context: UnsafeMutablePointer<TapRenderContext>,
    block: UnsafeMutablePointer<DSPBlock>,
    buffers: UnsafeMutableAudioBufferListPointer
) {
    let coefficients = block.pointee.compressor

    // At unity ratio, an envelope that has already released needs only
    // the constant makeup gain. Unity makeup leaves the samples untouched.
    var envelope = context.pointee.compressorEnvelopeDb
    if coefficients.slope == 0, envelope <= Compressor.reductionSilenceThreshold {
        if envelope != 0 {
            context.pointee.compressorEnvelopeDb = 0
            rack_u32_store(&context.pointee.compressorReductionBits, 0)
        }
        let gain = coefficients.constantMakeupGain
        if gain != 1 {
            rackWalkStereoPairs(buffers: buffers) { left, right in
                left *= gain
                right *= gain
            }
        }
        return
    }

    @inline(__always)
    func mix(left: inout Float, right: inout Float) {
        var target: Float = 0
        if coefficients.slope != 0 {
            // Stereo-linked: both channels use the same reduction. Below
            // the conservative knee bound the exact dB curve is already zero.
            let detector = max(abs(left), abs(right))
            if detector > coefficients.lowerKneeLinear {
                let decibels = detector > Compressor.linearFloor
                    ? 20 * log10f(detector)
                    : Compressor.floorDecibels
                target = rackCompressorTargetReduction(detectorDecibels: decibels, coefficients: coefficients)
            }
        }

        // Attack and release follow the reduction signal, not the raw level.
        if target != envelope {
            let coefficient = target > envelope ? coefficients.attackCoefficient : coefficients.releaseCoefficient
            envelope = rackSmooth(envelope, toward: target, coefficient: coefficient)
            if target == 0, envelope < Compressor.reductionSilenceThreshold { envelope = 0 }
        }

        let gain = envelope == 0
            ? coefficients.constantMakeupGain
            : powf(10, (coefficients.makeupDecibels - envelope) / 20)
        if gain != 1 {
            left *= gain
            right *= gain
        }
    }

    rackWalkStereoPairs(buffers: buffers, mix)
    context.pointee.compressorEnvelopeDb = envelope
    rack_u32_store(&context.pointee.compressorReductionBits, envelope.bitPattern)
}
