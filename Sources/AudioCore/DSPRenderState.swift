import Darwin

/// Filter state and smoothed gains, owned exclusively by the audio thread.
///
/// Nothing else reads or writes this. Filter state is not shared: the UI
/// publishes *coefficients* and the delay lines stay here, which is what keeps
/// a slider drag from corrupting a filter mid-sample.
struct DSPRenderState {
    var left = ChannelFilters()
    var right = ChannelFilters()

    /// Crossfeed's own filters — not part of either channel's section
    /// cascade above, because each one shapes a signal that crosses between
    /// channels: `crossfeedLeftFilter` rolls off the left signal on its way
    /// to bleeding into the right ear, `crossfeedRightFilter` the mirror.
    var crossfeedLeftFilter = Biquad()
    var crossfeedRightFilter = Biquad()

    /// Gains are smoothed rather than applied instantly. A gain that steps
    /// once per buffer is a discontinuity every 256 samples, and a run of them
    /// is the zipper noise you hear when a badly written mixer's fader moves.
    var preampGain: Float = 1
    var leftGain: Float = 1
    var rightGain: Float = 1

    /// Smoothed per-stream gains, matching `DSPBlock.streamGains`. Ramped for
    /// the same reason the master gains are: an app's volume slider that steps
    /// per buffer is as audible as any other.
    var streamGains: StreamGainStorage = DSPRenderState.unityStreamGains

    typealias StreamGainStorage = (
        Float, Float, Float, Float, Float, Float, Float, Float,
        Float, Float, Float, Float, Float, Float, Float, Float
    )

    static let unityStreamGains: StreamGainStorage = (
        1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1
    )

    /// One-pole coefficient, derived from the sample rate. Recomputed whenever
    /// the rate changes.
    var smoothingCoefficient: Float = DSPRenderState.smoothingCoefficient(forSampleRate: 48_000)

    /// Time constant for gain ramps. Fast enough to feel immediate, slow
    /// enough that the step is inaudible.
    static let smoothingSeconds: Double = 0.02

    static func smoothingCoefficient(forSampleRate sampleRate: Double) -> Float {
        guard sampleRate > 0 else { return 1 }
        return Float(1 - exp(-1 / (smoothingSeconds * sampleRate)))
    }

    /// Clear every delay line. Called when the signal is discontinuous — a
    /// device or sample rate change — because the state left behind belongs to
    /// a stream that no longer exists, and releasing it into the new one is an
    /// audible thump.
    mutating func reset() {
        left.reset()
        right.reset()
        crossfeedLeftFilter.reset()
        crossfeedRightFilter.reset()
    }

    struct ChannelFilters {
        /// Fourteen sections, matching `DSPBlock.SectionStorage`. First field,
        /// for the same pointer-aliasing reason.
        var sections: SectionStorage = ChannelFilters.emptySections
        var installedDesignGeneration: UInt64 = 0
        var drainingSections: UInt16 = 0

        typealias SectionStorage = (
            Biquad, Biquad, Biquad, Biquad, Biquad, Biquad,
            Biquad, Biquad, Biquad, Biquad, Biquad, Biquad,
            Biquad, Biquad
        )

        static let emptySections: SectionStorage = (
            Biquad(), Biquad(), Biquad(), Biquad(), Biquad(), Biquad(),
            Biquad(), Biquad(), Biquad(), Biquad(), Biquad(), Biquad(),
            Biquad(), Biquad()
        )

        mutating func reset() {
            drainingSections = 0
            withUnsafeMutablePointer(to: &self) { pointer in
                let filters = pointer.filtersBuffer
                for index in 0..<DSPChain.sectionCount {
                    filters[index].reset()
                }
            }
        }
    }
}

extension UnsafeMutablePointer<DSPRenderState> {
    /// The smoothed per-stream gains as a buffer.
    @inline(__always)
    var streamGainsBuffer: UnsafeMutableBufferPointer<Float> {
        let offset = MemoryLayout<DSPRenderState>.offset(of: \.streamGains) ?? 0
        return UnsafeMutableBufferPointer(
            start: UnsafeMutableRawPointer(self)
                .advanced(by: offset)
                .assumingMemoryBound(to: Float.self),
            count: DSPChain.maximumStreams
        )
    }
}

extension UnsafeMutablePointer<DSPRenderState.ChannelFilters> {
    /// Valid because `sections` is the first field.
    @inline(__always)
    var filtersBuffer: UnsafeMutableBufferPointer<Biquad> {
        UnsafeMutableBufferPointer(
            start: UnsafeMutableRawPointer(self).assumingMemoryBound(to: Biquad.self),
            count: DSPChain.sectionCount
        )
    }
}

// MARK: - The realtime chain

/// One-pole gain ramp: move `current` a fraction of the way toward `target`.
@inline(__always)
func rackSmooth(_ current: Float, toward target: Float, coefficient: Float) -> Float {
    let distance = target - current
    if abs(distance) <= 1e-6 { return target }
    let next = current + distance * coefficient
    if next != current || coefficient <= 0 { return next }

    // When a positive step rounds away, move by one representable value
    // toward the target. This preserves a gradual release at slow rates.
    return distance > 0 ? current.nextUp : current.nextDown
}

/// Run the published cascade and its gain ramp. Only install a new design
/// when its generation changes, keeping the previous DF2T state in place.
@inline(__always)
func rackProcessChannel(
    samples: UnsafeMutablePointer<Float>,
    frameCount: Int,
    stride: Int,
    channel: UnsafeMutablePointer<DSPRenderState.ChannelFilters>,
    block: UnsafeMutablePointer<DSPBlock>,
    gain: inout Float,
    targetGain: Float,
    smoothing: Float
) {
    let filters = channel.filtersBuffer
    var draining = channel.pointee.drainingSections
    if channel.pointee.installedDesignGeneration != block.pointee.designGeneration {
        let coefficients = block.sectionsBuffer
        draining = 0
        for index in 0..<DSPChain.sectionCount {
            filters[index].coefficients = coefficients[index]
            if coefficients[index] == .identity, filters[index].hasResidualState {
                draining |= UInt16(1) << index
            }
        }
        channel.pointee.installedDesignGeneration = block.pointee.designGeneration
        channel.pointee.drainingSections = draining
    }

    let activeCount = Int(block.pointee.activeSectionCount)
    if activeCount == 0, draining == 0 {
        if gain == targetGain {
            guard gain != 1 else { return }
            for frame in 0..<frameCount { samples[frame * stride] *= gain }
        } else {
            for frame in 0..<frameCount {
                gain = rackSmooth(gain, toward: targetGain, coefficient: smoothing)
                samples[frame * stride] *= gain
            }
        }
        return
    }

    let active = block.activeSectionIndicesBuffer
    var frame = 0
    if draining != 0 {
        var activeMask: UInt16 = 0
        for index in 0..<activeCount { activeMask |= UInt16(1) << Int(active[index]) }

        // Keep the original cascade order while an identity section shifts
        // out its two state values. The mask bounds this path to two frames.
        while frame < frameCount, draining != 0 {
            let offset = frame * stride
            var sample = samples[offset]
            var pending = activeMask | draining
            while pending != 0 {
                let index = pending.trailingZeroBitCount
                let bit = UInt16(1) << index
                if draining & bit != 0 {
                    sample = filters[index].drainIdentity(sample)
                    if !filters[index].hasResidualState {
                        filters[index].reset()
                        draining &= ~bit
                    }
                } else {
                    sample = filters[index].process(sample)
                }
                pending &= pending &- 1
            }
            gain = rackSmooth(gain, toward: targetGain, coefficient: smoothing)
            samples[offset] = sample * gain
            frame += 1
        }
        channel.pointee.drainingSections = draining
    }

    @inline(__always)
    func processActive(_ sample: Float) -> Float {
        var sample = sample
        for index in 0..<activeCount { sample = filters[Int(active[index])].process(sample) }
        return sample
    }

    if gain == targetGain {
        if activeCount == 0, gain == 1 { return }
        while frame < frameCount {
            let offset = frame * stride
            samples[offset] = processActive(samples[offset]) * gain
            frame += 1
        }
    } else {
        while frame < frameCount {
            let offset = frame * stride
            gain = rackSmooth(gain, toward: targetGain, coefficient: smoothing)
            samples[offset] = processActive(samples[offset]) * gain
            frame += 1
        }
    }
}

/// Run one channel's samples through the chain, in place.
///
/// Realtime. Multiplies and adds only: coefficients arrive pre-computed, and
/// the gain ramp is one multiply-add per sample.
///
/// - Parameters:
///   - stride: 1 for a deinterleaved buffer, or the channel count for an
///     interleaved one, where this channel's samples are every n-th.
@inline(__always)
func rackProcessChannel(
    samples: UnsafeMutablePointer<Float>,
    frameCount: Int,
    stride: Int,
    filters: UnsafeMutableBufferPointer<Biquad>,
    coefficients: UnsafeMutableBufferPointer<BiquadCoefficients>,
    gain: inout Float,
    targetGain: Float,
    smoothing: Float
) {
    // Coefficients are read once per buffer, not per sample: the published
    // block cannot change underneath us mid-buffer, and hoisting the loads
    // keeps the inner loop tight.
    var section = 0
    while section < DSPChain.sectionCount {
        filters[section].coefficients = coefficients[section]
        section += 1
    }

    var frame = 0
    while frame < frameCount {
        let index = frame * stride
        var sample = samples[index]

        var section = 0
        while section < DSPChain.sectionCount {
            sample = filters[section].process(sample)
            section += 1
        }

        // Ramped per sample, which is the point: a per-buffer step would be a
        // discontinuity however small the change.
        gain = rackSmooth(gain, toward: targetGain, coefficient: smoothing)
        samples[index] = sample * gain

        frame += 1
    }
}
