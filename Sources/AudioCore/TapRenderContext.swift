import CoreAudio
import Darwin
import RackRealtime

/// State shared between the IOProc and everyone else.
///
/// Allocated once, at a fixed address, and never moved or resized while the
/// IOProc is installed. The counters are lock-free atomics because the audio
/// thread writes them while the UI reads them and neither may wait for the
/// other. `dsp` is not atomic and does not need to be: it belongs to the audio
/// thread alone.
struct TapRenderContext {
    /// Frames rendered since the IOProc was installed. The primary sign of
    /// life: if this is climbing, audio is flowing.
    var framesRendered = RackAtomicU64()

    /// IOProc invocations. Together with `framesRendered` this gives the
    /// average buffer size actually being delivered.
    var buffersRendered = RackAtomicU64()

    /// Buffers where the tap delivered nothing at all. A few at startup is
    /// normal; a steady climb means the tap is installed but not receiving.
    var silentBuffers = RackAtomicU64()

    /// Buffers where input and output could not be matched up — a differing
    /// channel count or byte size.
    var mismatchedBuffers = RackAtomicU64()

    /// Channels across every input buffer of the last callback — what the tap
    /// (and the microphone, when there is one) is *actually* handing us.
    ///
    /// Published from here rather than read off the aggregate with
    /// `kAudioDevicePropertyStreamConfiguration`, because that property does
    /// not settle until some milliseconds after the taps are attached and there
    /// is no moment in `start()` at which asking it gives the right answer. It
    /// is also the more honest number for a readout whose whole job is spotting
    /// a format that is not what we expected: the device's opinion of its
    /// streams and the buffers arriving in the IOProc are exactly the two
    /// things that can disagree.
    var inputChannels = RackAtomicU32()

    /// Peak absolute sample since the last drain, as raw `Float` bits, taken
    /// *after* processing: a meter should show what is leaving the machine.
    var peakLeftBits = RackAtomicU32()
    var peakRightBits = RackAtomicU32()

    /// Cumulative sum of absolute sample values, as raw `Double`
    /// bits, and how many samples went into that sum — together these give
    /// the mean rectified magnitude a VU ballistic needs, which a peak alone
    /// cannot provide. Tracked per channel independently, the same way the
    /// peaks are, so interleaved and deinterleaved buffer layouts never need
    /// reconciling into one shared frame count.
    ///
    /// Published by the audio thread from its local running totals.
    /// `drainVU()` subtracts its last coherent snapshot instead of
    /// resetting shared memory while a render may be adding to it.
    var vuMagnitudeSumLeftBits = RackAtomicU64()
    var vuMagnitudeSumRightBits = RackAtomicU64()
    var vuSampleCountLeft = RackAtomicU64()
    var vuSampleCountRight = RackAtomicU64()

    /// Cumulative sums a phase-correlation coefficient needs:
    /// Σ(L·R), Σ(L²), Σ(R²), as raw `Double` bits. A frame count is not kept
    /// alongside these the way `vuSampleCount*` is — the ratio
    /// `Σ(L·R) / sqrt(Σ(L²)·Σ(R²))` is invariant to how many frames went
    /// into it, as long as both channels saw the same frames, which a
    /// correlation sum always does by construction (see
    /// `rackMeasureCorrelation`, which accumulates it one synchronized L/R
    /// pair at a time rather than per-channel).
    var correlationSumLRBits = RackAtomicU64()
    var correlationSumLLBits = RackAtomicU64()
    var correlationSumRRBits = RackAtomicU64()

    /// Even when a complete meter snapshot is available, odd while the audio
    /// thread is updating it. Every total is atomic too, so an overlapping
    /// read is safe even when the reader rejects that snapshot.
    var meterVersion = RackAtomicU64()
    // Sole audio-thread writer. No shared loads are needed to accumulate.
    var localMeterTotals = MeterTotals()
    var localMeterVersion: UInt64 = 0

    // The single control-side reader owns these drain baselines.
    var lastMeterSnapshot = MeterBaselines()

    var correlationEnabled = RackAtomicBool(_storage: true)

    /// Times the chain produced something that was not a finite number and
    /// the panic bypass was engaged automatically.
    var dspFaults = RackAtomicU64()

    /// Hard bypass. Separate from `DSPParameters.isBypassed` on purpose: this
    /// one is the panic path, settable without going through parameter
    /// compilation, and Phase 3 raises it when the chain misbehaves.
    var bypass = RackAtomicBool()

    /// Raised from off the audio thread to ask the next render to clear every
    /// piece of running state it owns — filter delay lines, the reverb and
    /// echo networks, and the compressor and limiter envelopes.
    ///
    /// A request rather than the deed, and that distinction is the point. All
    /// of that state belongs to the audio thread alone, which is what lets the
    /// rest of this struct be plain non-atomic memory. `retune` used to reach
    /// in and call `dsp.reset()` directly from the actor that handles device
    /// notifications, which is a write to twenty-eight biquads' worth of delay
    /// samples while an IOProc is halfway through reading them — a data race on
    /// the one path where nothing can be recovered afterwards. Consumed at the
    /// top of `rackRender`, which is the only moment nothing is half-written.
    var resetRequested = RackAtomicBool()

    /// Filter state and smoothed gains. Audio thread only.
    var dsp = DSPRenderState()

    /// The rate last adopted from a published block. Audio thread only.
    var sampleRate: Double = 48_000

    /// The howl detector's envelopes and its current cut. Audio thread only,
    /// like every other envelope here. See `Feedback.swift`.
    var feedback = FeedbackGuardState()
    var feedbackWasActive = false

    /// How far the microphone is currently being ducked, in dB, published for
    /// a lamp and a readout — the same "raw `Float` bits, last write wins"
    /// convention `limiterReductionBits` uses, and for the same reason: it is a
    /// live gauge, not something to accumulate.
    var feedbackDuckBits = RackAtomicU32()

    /// The compressor's envelope — the gain reduction currently in effect,
    /// smoothed by attack and release. Audio thread only, the same as every
    /// other running gain state in `dsp`; unlike the Sound Field Processor's
    /// engines this needs no allocation of its own, since it is one number,
    /// not a delay line.
    var compressorEnvelopeDb: Float = 0

    /// The compressor's current gain reduction, published for the meter to
    /// read — the same "raw `Float` bits in an atomic word" convention
    /// `peakLeftBits` uses. There is nothing to accumulate or reset here the
    /// way a peak is, so unlike `drainPeaks()` this is a plain read of
    /// whatever the audio thread wrote last, not a drain-and-clear.
    var compressorReductionBits = RackAtomicU32()

    /// The Sound Field Processor's own state: two full networks and the
    /// crossfade between them. Allocated once, here, when the context
    /// itself is — see `ReverbEngine.allocate()`. Freed by
    /// `TapSession.tearDown()` before the context is deallocated, since
    /// deallocating the context does nothing about memory a pointer *inside*
    /// it happens to own.
    var reverb = ReverbEngine.allocate()

    /// The reverb's wet/dry send — smoothed mix gains (ordinary gain-ramp
    /// smoothing, at the same 20 ms time constant as every other gain in the
    /// chain; distinct from `reverb`'s own ~50 ms preset crossfade, which
    /// smooths a voice being swapped out rather than a mix *knob* moving),
    /// whether the network is currently being stepped at all (the "disabled
    /// is genuinely no work, not merely silent" guarantee saturation and
    /// crossfeed already keep, extended to a stateful effect — starts
    /// inactive because reverb is off by default; the off→on edge clears the
    /// frozen lines via `ReverbEngine.silence()` so the tail builds from
    /// silence), and the one-pole coefficient for the ~50 ms preset
    /// crossfade, derived from the sample rate the same way
    /// `dsp.smoothingCoefficient` is and recomputed whenever the rate
    /// changes. Audio thread only.
    var reverbSend = WetDrySendState(
        crossfadeCoefficient: Reverb.crossfadeCoefficient(forSampleRate: 48_000)
    )

    /// The Sound Field Processor's echo, alongside its reverb — a second,
    /// independent effect in the same rack unit, mixed in after it. Same
    /// "two full networks and a crossfade" shape as `reverb`, for the same
    /// reason: switching echo presets must never reconfigure a delay line
    /// still feeding the output.
    var delay = DelayEngine.allocate()

    /// The delay's wet/dry send — see `reverbSend`; kept as a separate value
    /// because the two effects' mixes move independently. Audio thread only.
    var delaySend = WetDrySendState(
        crossfadeCoefficient: Delay.crossfadeCoefficient(forSampleRate: 48_000)
    )

    /// Smoothed stereo width — the last stage of the Sound Field Processor,
    /// after both reverb and delay. Ordinary gain-ramp smoothing again, at
    /// the standard 20 ms constant, so moving the knob does not click.
    var widthGain: Float = 1

    /// The limiter's current gain, chased down instantly and released
    /// smoothly. 1 is "not limiting", which is where it sits for any signal
    /// that never reaches the ceiling. Audio thread only.
    var limiterGain: Float = 1

    /// How far the limiter is pulling the output down right now, in dB,
    /// published for a meter — the same "raw `Float` bits in an atomic word,
    /// last write wins" convention `compressorReductionBits` uses, and for the
    /// same reason: this is a live gauge, not something to accumulate.
    var limiterReductionBits = RackAtomicU32()

    /// Where to read published parameters from. Set once at setup; nil means
    /// passthrough, which is the correct behaviour before anything is
    /// published.
    var exchange: UnsafeMutablePointer<ParameterExchange>?
    var slots: UnsafeMutablePointer<DSPBlock>?

    /// Where to drop samples for the analyzer. Nil, or a ring with its enable
    /// flag down, means the IOProc does no analysis work at all — which is the
    /// whole of what the display's `OFF` mode buys.
    var spectrum: UnsafeMutablePointer<SpectrumRingBuffer>?

    /// Where to drop stereo sample pairs for the goniometer. Same nil/disabled
    /// convention as `spectrum` — a scope nobody has selected costs one
    /// relaxed load per buffer and nothing else.
    var goniometer: UnsafeMutablePointer<GoniometerRingBuffer>?
}

// MARK: - Reading from the non-realtime side

extension UnsafeMutablePointer<TapRenderContext> {
    var framesRendered: UInt64 { rack_u64_load(&pointee.framesRendered) }
    var buffersRendered: UInt64 { rack_u64_load(&pointee.buffersRendered) }
    var silentBuffers: UInt64 { rack_u64_load(&pointee.silentBuffers) }
    var mismatchedBuffers: UInt64 { rack_u64_load(&pointee.mismatchedBuffers) }
    var dspFaults: UInt64 { rack_u64_load(&pointee.dspFaults) }

    /// Channels across the last callback's input buffers — see
    /// `TapRenderContext.inputChannels`.
    var inputChannelCount: Int { Int(rack_u32_load(&pointee.inputChannels)) }

    /// Read the peak levels and reset them, so a meter shows the maximum since
    /// it last looked rather than since the engine started.
    func drainPeaks() -> (left: Float, right: Float) {
        (
            Float(bitPattern: rack_u32_exchange(&pointee.peakLeftBits, 0)),
            Float(bitPattern: rack_u32_exchange(&pointee.peakRightBits, 0))
        )
    }

    /// Read the mean rectified magnitude since the last snapshot —
    /// the input a VU ballistic filters, as opposed to the peak `drainPeaks()`
    /// hands a peak meter. Zero, not NaN, when nothing was rendered in the
    /// window: an idle channel is silence, not an undefined average.
    func drainVU() -> (leftAverage: Float, rightAverage: Float) {
        guard let totals = meterSnapshot() else { return (0, 0) }
        let previous = pointee.lastMeterSnapshot.vu
        pointee.lastMeterSnapshot.vu = totals
        return totals.vu(since: previous)
    }

    /// Read the phase-correlation coefficient for the window since the last
    /// snapshot, using differences of cumulative totals.
    ///
    /// `Σ(L·R) / sqrt(Σ(L²)·Σ(R²))`: +1 when the channels are identical, 0
    /// when unrelated, −1 when fully out of phase. Either energy sum being
    /// zero — one or both channels silent — makes the ratio undefined
    /// (0/0), and 0 is returned instead: silence is not a phase fault, so it
    /// reads as the same "nothing wrong" center a healthy wide-stereo signal
    /// would, rather than drifting the needle toward either edge on no
    /// evidence at all.
    func drainCorrelation() -> Float {
        guard let totals = meterSnapshot() else { return 0 }
        let previous = pointee.lastMeterSnapshot.correlation
        pointee.lastMeterSnapshot.correlation = totals
        return totals.correlation(since: previous)
    }

    /// Drain VU and phase correlation against the same published render.
    func drainMeters() -> (vuLeft: Float, vuRight: Float, correlation: Float) {
        guard let totals = meterSnapshot() else { return (0, 0, 0) }
        let previous = pointee.lastMeterSnapshot
        pointee.lastMeterSnapshot = MeterBaselines(vu: totals, correlation: totals)
        let vu = totals.vu(since: previous.vu)
        return (vu.leftAverage, vu.rightAverage, totals.correlation(since: previous.correlation))
    }

    func setCorrelationEnabled(_ enabled: Bool) {
        rack_bool_store(&pointee.correlationEnabled, enabled)
    }

    /// The compressor's gain reduction right now, in dB, always ≥ 0. Not a
    /// drain — the audio thread overwrites this every buffer regardless of
    /// whether anyone is reading it, so this is just today's reading of a
    /// live gauge, not something that needs resetting after.
    var compressorReductionDecibels: Float {
        Float(bitPattern: rack_u32_load(&pointee.compressorReductionBits))
    }

    /// How far the limiter is pulling the output down right now, in dB, always
    /// ≥ 0. Not a drain, for the same reason `compressorReductionDecibels` is
    /// not one.
    var limiterReductionDecibels: Float {
        Float(bitPattern: rack_u32_load(&pointee.limiterReductionBits))
    }

    /// How far the howl detector is currently cutting the microphone, in dB,
    /// always ≥ 0. Zero for any room that never howls, which is the point.
    var feedbackDuckDecibels: Float {
        Float(bitPattern: rack_u32_load(&pointee.feedbackDuckBits))
    }

    var isBypassed: Bool {
        get { rack_bool_load(&pointee.bypass) }
        nonmutating set { rack_bool_store(&pointee.bypass, newValue) }
    }

    /// Ask the audio thread to clear its running state before the next buffer
    /// — see `TapRenderContext.resetRequested` for why this is a request and
    /// not a call to `reset()` from here.
    ///
    /// Release ordering, for the same reason parameter publication uses it:
    /// the request is consumed at the start of a buffer. Render state itself
    /// must only be written by that reader, never by this caller.
    func requestReset() {
        rack_bool_store_release(&pointee.resetRequested, true)
    }
}

// MARK: - The realtime path
//
// Everything below runs on the audio thread. Read the realtime rules in
// AUDIO.md before changing any of it. In short: no allocation, no locks, no
// ARC, no logging, no throwing.

/// Capture, process, render.
///
/// The order is: copy the tap's input to the output buffers, then process
/// those buffers in place. Doing it in place avoids a scratch buffer, and the
/// copy has to happen anyway.
@inline(__always)
func rackRender(
    context: UnsafeMutablePointer<TapRenderContext>,
    input: UnsafePointer<AudioBufferList>,
    output: UnsafeMutablePointer<AudioBufferList>
) {
    // Denormals are flushed for the duration of the render and the previous
    // mode restored afterwards — the thread belongs to Core Audio, not to us.
    let denormalMode = rack_denormals_disable()
    defer { rack_denormals_restore(denormalMode) }

    // Value-type wrappers that compute offsets into the buffer list. No
    // allocation, no retain.
    let inputBuffers = UnsafeMutableAudioBufferListPointer(
        UnsafeMutablePointer(mutating: input)
    )
    let outputBuffers = UnsafeMutableAudioBufferListPointer(output)

    rack_u64_add(&context.pointee.buffersRendered, 1)

    // Before anything is read, so nothing this buffer produces is built on
    // half-cleared state.
    if rack_bool_load(&context.pointee.resetRequested),
       rack_bool_exchange_ordered(&context.pointee.resetRequested, false) {
        rackResetRunningState(context: context)
    }

    let outputCount = outputBuffers.count
    guard outputCount > 0 else { return }

    let inputCount = inputBuffers.count

    // What the tap is actually delivering, for the diagnostics readout. A walk
    // of at most seventeen buffer headers, no sample data touched.
    var inputChannels: UInt32 = 0
    var header = 0
    while header < inputCount {
        inputChannels &+= inputBuffers[header].mNumberChannels
        header += 1
    }
    rack_u32_store(&context.pointee.inputChannels, inputChannels)

    if inputCount == 0 {
        silenceAll(outputBuffers)
        rack_u64_add(&context.pointee.silentBuffers, 1)
        return
    }

    // The published parameter block is acquired exactly once per buffer, here,
    // and threaded through every pass. Each pass used to acquire it for itself;
    // because the triple buffer's dirty bit is consumed on the
    // first acquire, the seven acquires that followed only ever re-read the
    // same slot — so all that repetition bought was seven extra atomic
    // exchanges a buffer. Nil means nothing has been published yet: passthrough,
    // the correct state before the first `setParameters`.
    let block: UnsafeMutablePointer<DSPBlock>?
    if let exchange = context.pointee.exchange, let slots = context.pointee.slots {
        block = rackAcquireBlock(exchange: exchange, slots: slots)
    } else {
        block = nil
    }

    if let block, block.pointee.sampleRate != context.pointee.sampleRate {
        context.pointee.sampleRate = block.pointee.sampleRate
        context.pointee.dsp.smoothingCoefficient = block.pointee.smoothingCoefficient
        context.pointee.reverbSend.crossfadeCoefficient = block.pointee.reverbCrossfadeCoefficient
        context.pointee.delaySend.crossfadeCoefficient = block.pointee.delayCrossfadeCoefficient
        rackResetRunningState(context: context, block: block)
    }

    if context.pointee.feedbackWasActive, block?.pointee.feedback.isActive != true {
        context.pointee.feedback.reset()
        context.pointee.feedbackWasActive = false
        rack_u32_store(&context.pointee.feedbackDuckBits, 0)
    }

    // With per-application taps the aggregate presents one input stream per
    // tap, and they have to be summed with individual gains rather than
    // copied. The single-stream path below is left exactly as it was: it is
    // what Phases 1–3 proved, and it is what keeps the flat-EQ null test
    // bit-identical.
    if let block, let mixed = rackMixStreams(
        context: context, block: block, input: inputBuffers, output: outputBuffers
    ) {
        rack_u64_add(&context.pointee.framesRendered, mixed)
        let limiterBlock = rackApplyChain(context: context, block: block, buffers: outputBuffers) ? block : nil
        rackMeasureAndCapture(context: context, buffers: outputBuffers, limiterBlock: limiterBlock)
        return
    }

    var framesThisPass: UInt64 = 0
    var sawAnyInput = false
    var mismatched = false

    var index = 0
    while index < outputCount {
        let destination = outputBuffers[index]
        guard let destinationData = destination.mData, destination.mDataByteSize > 0 else {
            index += 1
            continue
        }

        // More output buffers than the tap provides: the remainder must still
        // be written, or the device plays whatever was left in them.
        guard index < inputCount else {
            memset(destinationData, 0, Int(destination.mDataByteSize))
            mismatched = true
            index += 1
            continue
        }

        let source = inputBuffers[index]
        guard let sourceData = source.mData else {
            memset(destinationData, 0, Int(destination.mDataByteSize))
            mismatched = true
            index += 1
            continue
        }
        let copyBytes = min(source.mDataByteSize, destination.mDataByteSize)

        if copyBytes > 0 {
            memcpy(destinationData, sourceData, Int(copyBytes))
            sawAnyInput = true

            if index == 0 {
                let bytesPerFrame = UInt32(MemoryLayout<Float>.size)
                    * max(destination.mNumberChannels, 1)
                framesThisPass = UInt64(copyBytes / max(bytesPerFrame, 1))
            }
        }

        // Anything the tap did not fill has to be zeroed for the same reason.
        if copyBytes < destination.mDataByteSize {
            memset(
                destinationData.advanced(by: Int(copyBytes)),
                0,
                Int(destination.mDataByteSize - copyBytes)
            )
            mismatched = true
        }

        index += 1
    }

    let limiterBlock: UnsafeMutablePointer<DSPBlock>?
    if let block, rackApplyChain(context: context, block: block, buffers: outputBuffers) {
        limiterBlock = block
    } else {
        limiterBlock = nil
    }
    rackMeasureAndCapture(context: context, buffers: outputBuffers, limiterBlock: limiterBlock)

    rack_u64_add(&context.pointee.framesRendered, framesThisPass)
    if !sawAnyInput { rack_u64_add(&context.pointee.silentBuffers, 1) }
    if mismatched { rack_u64_add(&context.pointee.mismatchedBuffers, 1) }
}

/// Clear everything the audio thread carries from one buffer to the next.
///
/// Called for a discontinuity — a sample rate change, or a poisoned buffer —
/// and it has to be *everything*, which is what `dsp.reset()` on its own was
/// not. That covers the biquads and the crossfeed filters and stops there,
/// leaving the two places state actually persists longest untouched: the
/// reverb's eight feedback lines and the echo's four, each holding seconds of
/// audio. After a rate change those seconds belong to a stream that no longer
/// exists and get released into the new one at the wrong pitch; after a NaN
/// fault they hold the NaN itself, which is the case AUDIO.md calls permanent
/// — it propagates round the feedback path forever and the channel never
/// recovers, so the one routine that exists to recover from it has to reach
/// them.
///
/// The two envelopes go with them for the same reason: a compressor holding
/// 12 dB of reduction earned from the old stream would spend its whole release
/// time getting off the new one's first note.
///
/// Realtime-safe: `silence()` invalidates the old contents by resetting line
/// metadata, as when a send wakes from idle. Nothing here allocates.
@inline(__always)
private func rackResetRunningState(
    context: UnsafeMutablePointer<TapRenderContext>,
    block: UnsafeMutablePointer<DSPBlock>? = nil
) {
    context.pointee.dsp.reset()
    if let block {
        context.pointee.reverb.reset(to: block.pointee.reverb)
        context.pointee.delay.reset(to: block.pointee.delay)
    } else {
        context.pointee.reverb.silence()
        context.pointee.delay.silence()
    }
    context.pointee.compressorEnvelopeDb = 0
    context.pointee.limiterGain = 1
    context.pointee.feedback.reset()
    context.pointee.feedbackWasActive = false
    rack_u32_store(&context.pointee.feedbackDuckBits, Float(0).bitPattern)
    rack_u32_store(&context.pointee.compressorReductionBits, Float(0).bitPattern)
    rack_u32_store(&context.pointee.limiterReductionBits, Float(0).bitPattern)
}

/// Apply the full DSP chain to the output buffers, in the amplifier's fixed
/// order. The bypass test the seven passes used to each make for themselves —
/// the panic flag on the context and the block's own bypass — is made once
/// here instead. The result also controls the limiter in the meter pass.
@inline(__always)
private func rackApplyChain(
    context: UnsafeMutablePointer<TapRenderContext>,
    block: UnsafeMutablePointer<DSPBlock>,
    buffers: UnsafeMutableAudioBufferListPointer
) -> Bool {
    guard !rack_bool_load(&context.pointee.bypass), !block.pointee.isBypassed else { return false }

    rackProcess(context: context, block: block, buffers: buffers)
    rackProcessSaturation(context: context, block: block, buffers: buffers)
    rackProcessCompressor(context: context, block: block, buffers: buffers)
    rackProcessReverb(context: context, block: block, buffers: buffers)
    rackProcessDelay(context: context, block: block, buffers: buffers)
    rackProcessWidth(context: context, block: block, buffers: buffers)
    rackProcessCrossfeed(context: context, block: block, buffers: buffers)
    return true
}

/// The always-on tail of every render, run whether or not the chain above was
/// bypassed: the level measurement (which also arms the panic bypass and feeds
/// the peak/VU meters), then the correlation, goniometer and spectrum captures.
///
/// The safety net inside it: if the chain has produced anything that is not a
/// finite number, the filters are poisoned — NaN propagates through the delay
/// line and never leaves — and whatever reaches the DAC is at best noise.
/// Engage the panic bypass, clear the state, and silence this one buffer. A
/// click is recoverable; a burst of full-scale noise into headphones is not,
/// and permanent silence is what this exists to prevent.
@inline(__always)
private func rackMeasureAndCapture(
    context: UnsafeMutablePointer<TapRenderContext>,
    buffers: UnsafeMutableAudioBufferListPointer,
    limiterBlock: UnsafeMutablePointer<DSPBlock>?
) {
    let correlation = rack_bool_load(&context.pointee.correlationEnabled)
    let valid: Bool
    if buffers.count == 1 {
        let stereo = buffers[0]
        let frameBytes = 2 * MemoryLayout<Float>.size
        if stereo.mNumberChannels == 2, let data = stereo.mData,
           stereo.mDataByteSize > 0, Int(stereo.mDataByteSize) % frameBytes == 0 {
            let left = data.assumingMemoryBound(to: Float.self)
            valid = rackLimitAndMeasureStereo(
                context: context, left: left, right: left + 1,
                frameCount: Int(stereo.mDataByteSize) / frameBytes, stride: 2,
                limiter: limiterBlock?.pointee.limiter, correlation: correlation
            )
        } else {
            valid = rackLimitAndMeasureFallback(
                context: context, buffers: buffers, limiterBlock: limiterBlock, correlation: correlation
            )
        }
    } else if buffers.count == 2,
              buffers[0].mNumberChannels == 1, buffers[1].mNumberChannels == 1,
              let left = buffers[0].mData, let right = buffers[1].mData,
              buffers[0].mDataByteSize == buffers[1].mDataByteSize {
        valid = rackLimitAndMeasureStereo(
            context: context, left: left.assumingMemoryBound(to: Float.self),
            right: right.assumingMemoryBound(to: Float.self),
            frameCount: Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size, stride: 1,
            limiter: limiterBlock?.pointee.limiter, correlation: correlation
        )
    } else {
        valid = rackLimitAndMeasureFallback(
            context: context, buffers: buffers, limiterBlock: limiterBlock, correlation: correlation
        )
    }

    if !valid {
        rack_bool_store(&context.pointee.bypass, true)
        rackResetRunningState(context: context)
        rack_u64_add(&context.pointee.dspFaults, 1)
        silenceAll(buffers)
    }

    context.publishMeterTotals()
    rackCaptureGoniometer(context: context, buffers: buffers)
    rackCaptureSpectrum(context: context, buffers: buffers)
}

/// Common stereo layouts need only one walk. The limiter is last in the
/// chain, so peak, VU, fault detection and correlation all see its output.
@inline(__always)
private func rackLimitAndMeasureStereo(
    context: UnsafeMutablePointer<TapRenderContext>,
    left: UnsafeMutablePointer<Float>,
    right: UnsafeMutablePointer<Float>,
    frameCount: Int,
    stride: Int,
    limiter: LimiterCoefficients?,
    correlation: Bool
) -> Bool {
    var gain = context.pointee.limiterGain
    let limiting: Bool
    let ceiling: Float
    let release: Float
    if let limiter {
        limiting = limiter.isActive || gain < 1
        ceiling = limiter.isActive ? limiter.ceiling : .greatestFiniteMagnitude
        release = limiter.releaseCoefficient
    } else {
        limiting = false
        ceiling = 1
        release = 1
    }

    var peakLeft: Float = 0
    var peakRight: Float = 0
    var sumLeft: Float = 0
    var sumRight: Float = 0
    var combinedMagnitude: Float = 0
    var sumLR: Float = 0
    var sumLL: Float = 0
    var sumRR: Float = 0
    for frame in 0..<frameCount {
        let index = frame * stride
        var l = left[index]
        var r = right[index]
        var magnitudeLeft = abs(l)
        var magnitudeRight = abs(r)
        if limiting {
            gain = rackLimiterGain(
                gain, peak: max(magnitudeLeft, magnitudeRight), ceiling: ceiling, release: release
            )
            if gain != 1 {
                l *= gain
                r *= gain
                left[index] = l
                right[index] = r
                magnitudeLeft = abs(l)
                magnitudeRight = abs(r)
            }
        }

        if magnitudeLeft > peakLeft { peakLeft = magnitudeLeft }
        if magnitudeRight > peakRight { peakRight = magnitudeRight }
        sumLeft += magnitudeLeft
        sumRight += magnitudeRight
        if stride == 2 { combinedMagnitude += magnitudeLeft + magnitudeRight }
        if correlation {
            sumLR += l * r
            sumLL += l * l
            sumRR += r * r
        }
    }

    if limiting { rackPublishLimiterGain(context: context, gain: gain) }

    // A Float sum propagates both NaN and infinity. For planar buffers the
    // left channel was historically published before checking the right one.
    guard sumLeft.isFinite, combinedMagnitude.isFinite else { return false }
    rackPublishLevel(
        peak: peakLeft, sum: sumLeft, count: UInt64(frameCount),
        peakBits: &context.pointee.peakLeftBits,
        magnitude: &context.pointee.localMeterTotals.leftMagnitude,
        sampleCount: &context.pointee.localMeterTotals.leftCount
    )
    guard sumRight.isFinite else { return false }
    rackPublishLevel(
        peak: peakRight, sum: sumRight, count: UInt64(frameCount),
        peakBits: &context.pointee.peakRightBits,
        magnitude: &context.pointee.localMeterTotals.rightMagnitude,
        sampleCount: &context.pointee.localMeterTotals.rightCount
    )
    if correlation, sumLR.isFinite, sumLL.isFinite, sumRR.isFinite {
        context.pointee.localMeterTotals.lr += Double(sumLR)
        context.pointee.localMeterTotals.ll += Double(sumLL)
        context.pointee.localMeterTotals.rr += Double(sumRR)
    }
    return true
}

@inline(__always)
private func rackLimitAndMeasureFallback(
    context: UnsafeMutablePointer<TapRenderContext>,
    buffers: UnsafeMutableAudioBufferListPointer,
    limiterBlock: UnsafeMutablePointer<DSPBlock>?,
    correlation: Bool
) -> Bool {
    if let limiterBlock { rackProcessLimiter(context: context, block: limiterBlock, buffers: buffers) }
    guard rackMeasureLevels(context: context, buffers: buffers) else { return false }
    if correlation { rackMeasureCorrelation(context: context, buffers: buffers) }
    return true
}

/// Hand the analyzer what is leaving the machine.
///
/// Deliberately placed after processing, so the display shows the sound the
/// user is hearing rather than the sound before the equalizer touched it — the
/// same reasoning that puts the peak meters where they are.
///
/// The IOProc's entire share of the analyzer is this: a flag test, and a copy.
/// The window, the transform and the band folding all happen on another thread
/// reading the other end of the ring. Nothing here allocates, waits, or takes
/// longer than the buffer it was given.
@inline(__always)
private func rackCaptureSpectrum(
    context: UnsafeMutablePointer<TapRenderContext>,
    buffers: UnsafeMutableAudioBufferListPointer
) {
    guard let ring = context.pointee.spectrum,
          rack_bool_load(&ring.pointee.isEnabled)
    else { return }

    // Buffer zero only. Interleaved, it already carries both channels and is
    // summed to mono on the way in; deinterleaved, it is the left channel and
    // the right is a separate buffer this does not go looking for. A spectrum
    // of one channel is a spectrum; a second ring and a second transform to
    // average two that almost always agree is not worth the audio thread's
    // time.
    let buffer = buffers[0]
    guard let data = buffer.mData, buffer.mDataByteSize > 0 else { return }

    let channels = Int(max(buffer.mNumberChannels, 1))
    let frameCount = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
    guard frameCount > 0 else { return }

    rackSpectrumPush(
        ring: ring,
        samples: data.assumingMemoryBound(to: Float.self),
        frameCount: frameCount,
        channels: channels
    )
}

/// Hand the goniometer what is leaving the machine, the same "after
/// processing, gated by an enable flag" reasoning `rackCaptureSpectrum`
/// documents.
@inline(__always)
private func rackCaptureGoniometer(
    context: UnsafeMutablePointer<TapRenderContext>,
    buffers: UnsafeMutableAudioBufferListPointer
) {
    guard let ring = context.pointee.goniometer,
          rack_bool_load(&ring.pointee.isEnabled)
    else { return }
    rackGoniometerPush(ring: ring, buffers: buffers)
}

/// Apply the graphic-EQ cascade and per-channel gain to the output buffers, in
/// place — the first stage of the chain. Bypass (the panic flag and the block's
/// own switch) is handled once by `rackApplyChain` before this is called, so a
/// fault in parameter compilation still can never mean silence.
@inline(__always)
private func rackProcess(
    context: UnsafeMutablePointer<TapRenderContext>,
    block: UnsafeMutablePointer<DSPBlock>,
    buffers: UnsafeMutableAudioBufferListPointer
) {
    let smoothing = context.pointee.dsp.smoothingCoefficient
    let output = block.pointee.outputGain

    // Preamp, volume and balance fold into one per-channel gain: one multiply
    // per sample rather than three, and one ramp rather than three chasing
    // each other.
    let targetLeft = output * block.pointee.leftGain
    let targetRight = output * block.pointee.rightGain

    var leftGain = context.pointee.dsp.leftGain
    var rightGain = context.pointee.dsp.rightGain

    @inline(__always)
    func processLeft(_ samples: UnsafeMutablePointer<Float>, frames: Int, stride: Int) {
        withUnsafeMutablePointer(to: &context.pointee.dsp.left) { channel in
            rackProcessChannel(
                samples: samples, frameCount: frames, stride: stride, channel: channel, block: block,
                gain: &leftGain, targetGain: targetLeft, smoothing: smoothing
            )
        }
    }

    @inline(__always)
    func processRight(_ samples: UnsafeMutablePointer<Float>, frames: Int, stride: Int) {
        withUnsafeMutablePointer(to: &context.pointee.dsp.right) { channel in
            rackProcessChannel(
                samples: samples, frameCount: frames, stride: stride, channel: channel, block: block,
                gain: &rightGain, targetGain: targetRight, smoothing: smoothing
            )
        }
    }

    var index = 0
    while index < buffers.count {
        let buffer = buffers[index]
        guard let data = buffer.mData, buffer.mDataByteSize > 0 else {
            index += 1
            continue
        }
        let samples = data.assumingMemoryBound(to: Float.self)
        let channels = Int(max(buffer.mNumberChannels, 1))
        let frameCount = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)

        if channels >= 2 {
            // Interleaved: this one buffer carries both channels.
            processLeft(samples, frames: frameCount, stride: channels)
            processRight(samples + 1, frames: frameCount, stride: channels)
        } else if index % 2 == 1 {
            // Deinterleaved: even buffers are left, odd are right.
            processRight(samples, frames: frameCount, stride: 1)
        } else {
            processLeft(samples, frames: frameCount, stride: 1)
        }

        index += 1
    }
    context.pointee.dsp.leftGain = leftGain
    context.pointee.dsp.rightGain = rightGain
}

/// Walks every buffer, handing each stereo frame to `mix` as a pair of
/// mutable samples — interleaved (one buffer, both channels side by side)
/// or deinterleaved (even buffers left, odd right, the same pairing
/// `rackProcess` assumes). A buffer with no partner (an odd channel count)
/// is left untouched rather than guessed at.
///
/// Factored out of `rackProcessReverb` once `rackProcessDelay` needed the
/// identical walk over a different effect — two real call sites, not a
/// speculative one.
@inline(__always)
func rackWalkStereoPairs(
    buffers: UnsafeMutableAudioBufferListPointer,
    _ mix: (inout Float, inout Float) -> Void
) {
    var index = 0
    while index < buffers.count {
        let buffer = buffers[index]
        guard let data = buffer.mData, buffer.mDataByteSize > 0 else {
            index += 1
            continue
        }
        let samples = data.assumingMemoryBound(to: Float.self)
        let channels = Int(max(buffer.mNumberChannels, 1))
        let frameCount = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)

        if channels >= 2 {
            var frame = 0
            while frame < frameCount {
                let leftIndex = frame * channels
                mix(&samples[leftIndex], &samples[leftIndex + 1])
                frame += 1
            }
        } else if index % 2 == 0, index + 1 < buffers.count {
            let rightBuffer = buffers[index + 1]
            guard let rightData = rightBuffer.mData, rightBuffer.mDataByteSize > 0 else {
                index += 1
                continue
            }
            let rightSamples = rightData.assumingMemoryBound(to: Float.self)
            // Bounded by the *shorter* of the pair. The two buffers of a
            // deinterleaved frame normally carry the same count, but nothing
            // here is in a position to insist on it, and taking the left
            // buffer's count on trust writes past the end of a shorter right
            // one — a heap overrun on the audio thread, which is the one place
            // it cannot be recovered from.
            let pairedFrames = min(
                frameCount, Int(rightBuffer.mDataByteSize) / MemoryLayout<Float>.size
            )
            var frame = 0
            while frame < pairedFrames {
                mix(&samples[frame], &rightSamples[frame])
                frame += 1
            }
            index += 1
        }

        index += 1
    }
}

/// Sum every tap stream into the output, each at its own gain.
///
/// Returns the frame count when it handled the buffer, or nil to fall through
/// to the single-stream copy path.
///
/// The aggregate presents its taps as input streams in tap-list order, so
/// input buffer *i* is tap *i*: slot 0 the global tap, 1… the individually
/// controlled applications. If that correspondence does not hold — a differing
/// buffer count — this declines rather than guessing, and the caller copies
/// stream 0 as before. Guessing here would mean applying one app's volume to
/// another's audio.
@inline(__always)
private func rackMixStreams(
    context: UnsafeMutablePointer<TapRenderContext>,
    block: UnsafeMutablePointer<DSPBlock>,
    input: UnsafeMutableAudioBufferListPointer,
    output: UnsafeMutableAudioBufferListPointer
) -> UInt64? {
    let streamCount = Int(block.pointee.streamCount)
    guard streamCount > 1 else { return nil }
    guard input.count == streamCount, output.count >= 1 else { return nil }

    let destination = output[0]
    guard let destinationData = destination.mData, destination.mDataByteSize > 0 else {
        return nil
    }

    let channels = Int(max(destination.mNumberChannels, 1))
    let frameCount = Int(destination.mDataByteSize) / (MemoryLayout<Float>.size * channels)
    let sampleCount = frameCount * channels
    let target = destinationData.assumingMemoryBound(to: Float.self)

    memset(destinationData, 0, Int(destination.mDataByteSize))

    let smoothing = context.pointee.dsp.smoothingCoefficient
    let targetGains = block.streamGainsBuffer
    let feedback = block.pointee.feedback

    withUnsafeMutablePointer(to: &context.pointee.dsp) { dsp in
        let currentGains = dsp.streamGainsBuffer

        var stream = 0
        while stream < streamCount {
            let source = input[stream]
            guard let sourceData = source.mData, source.mDataByteSize > 0 else {
                stream += 1
                continue
            }
            let samples = sourceData.assumingMemoryBound(to: Float.self)
            let sourceChannels = Int(max(source.mNumberChannels, 1))

            var gain = currentGains[stream]
            var wanted = targetGains[stream]

            // The microphone, and only the microphone: measured before its
            // gain is applied, and ducked by whatever the detector concluded
            // from the previous buffer. One buffer of latency is right rather
            // than merely tolerable — a howl takes tens of milliseconds to
            // become loud, and acting on this buffer's own measurement would
            // mean measuring a signal we had already changed.
            let measureMic = feedback.isActive && Int32(stream) == feedback.micStream
            if measureMic {
                wanted *= context.pointee.feedback.duckGain
            }

            if sourceChannels == 1, channels >= 2 {
                // A mono source into a stereo mix: a microphone, in practice.
                // Each sample feeds both channels, which centres it — the
                // right default for a monitored voice, and the reason this
                // needs its own loop rather than the element-wise sum below.
                // Summing element-wise would send the first half of the mic's
                // buffer to alternating L/R samples and leave the second half
                // of the frame untouched, which is noise, not a signal.
                //
                // Keyed on the buffer describing itself as mono rather than on
                // the stream index: `TapSession.micStreamIndex` records where
                // the microphone is *expected*, and this stays correct even if
                // that expectation is ever wrong.
                let availableFrames = min(
                    frameCount, Int(source.mDataByteSize) / MemoryLayout<Float>.size
                )
                @inline(__always)
                func mixMono(_ frame: Int, _ value: Float) {
                    let base = frame * channels
                    target[base] += value
                    target[base + 1] += value
                }

                if measureMic, availableFrames > 0 {
                    // Measure the unscaled mic only while the guard is active.
                    var sumOfSquares: Float = 0
                    var micPeak: Float = 0
                    let ramping = gain != wanted
                    for frame in 0..<availableFrames {
                        if ramping { gain = rackSmooth(gain, toward: wanted, coefficient: smoothing) }
                        let raw = samples[frame]
                        sumOfSquares += raw * raw
                        let magnitude = abs(raw)
                        if magnitude > micPeak { micPeak = magnitude }
                        mixMono(frame, raw * gain)
                    }

                    rackAdvanceFeedbackGuard(
                        context: context, coefficients: feedback,
                        sumOfSquares: sumOfSquares, peak: micPeak, frameCount: availableFrames
                    )
                } else if gain == wanted {
                    for frame in 0..<availableFrames { mixMono(frame, samples[frame] * gain) }
                } else {
                    for frame in 0..<availableFrames {
                        gain = rackSmooth(gain, toward: wanted, coefficient: smoothing)
                        mixMono(frame, samples[frame] * gain)
                    }
                }
            } else {
                let available = min(
                    sampleCount, Int(source.mDataByteSize) / MemoryLayout<Float>.size
                )
                if channels == 2 {
                    // Both sides of a frame use the same gain. A trailing
                    // partial frame gets the next ramp step for its left sample.
                    let fullSamples = available & ~1
                    var index = 0
                    if gain == wanted {
                        while index < fullSamples {
                            target[index] += samples[index] * gain
                            target[index + 1] += samples[index + 1] * gain
                            index += 2
                        }
                    } else {
                        while index < fullSamples {
                            gain = rackSmooth(gain, toward: wanted, coefficient: smoothing)
                            target[index] += samples[index] * gain
                            target[index + 1] += samples[index + 1] * gain
                            index += 2
                        }
                    }
                    if fullSamples < available {
                        gain = rackSmooth(gain, toward: wanted, coefficient: smoothing)
                        target[fullSamples] += samples[fullSamples] * gain
                    }
                } else if gain == wanted {
                    for index in 0..<available { target[index] += samples[index] * gain }
                } else {
                    var index = 0
                    while index < available {
                        gain = rackSmooth(gain, toward: wanted, coefficient: smoothing)
                        let end = min(index + channels, available)
                        while index < end {
                            target[index] += samples[index] * gain
                            index += 1
                        }
                    }
                }
            }
            currentGains[stream] = gain
            stream += 1
        }
    }

    return UInt64(frameCount)
}

/// Step the howl detector on this buffer's microphone measurement and publish
/// the cut it settled on.
///
/// The arithmetic lives in `rackFeedbackDuck`, which is pure and tested on its
/// own; this is the part that has to know where the numbers came from and
/// where the answer goes.
@inline(__always)
private func rackAdvanceFeedbackGuard(
    context: UnsafeMutablePointer<TapRenderContext>,
    coefficients: FeedbackCoefficients,
    sumOfSquares: Float,
    peak: Float,
    frameCount: Int
) {
    context.pointee.feedbackWasActive = true
    let rms = (sumOfSquares / Float(frameCount)).squareRoot()
    let elapsed = Float(frameCount) / coefficients.sampleRate

    let duck = rackFeedbackDuck(
        state: &context.pointee.feedback,
        coefficients: coefficients,
        rms: rms,
        peak: peak,
        elapsed: elapsed
    )

    // Positive decibels of cut, matching the compressor and limiter meters.
    let decibels = duck < 1 ? -20 * log10f(max(duck, 1e-6)) : 0
    rack_u32_store(&context.pointee.feedbackDuckBits, decibels.bitPattern)
}

@inline(__always)
private func silenceAll(_ buffers: UnsafeMutableAudioBufferListPointer) {
    var index = 0
    while index < buffers.count {
        if let data = buffers[index].mData {
            memset(data, 0, Int(buffers[index].mDataByteSize))
        }
        index += 1
    }
}

/// Track the loudest sample leaving each channel, and the mean rectified
/// magnitude a VU ballistic needs alongside it.
///
/// Handles both layouts Core Audio may hand us: deinterleaved, where each
/// buffer carries one channel and the buffer index selects L or R; and
/// interleaved, where a single buffer carries both and samples alternate.
/// - Returns: false if the output contains anything that is not a finite
///   number, which is the caller's signal to bypass.
@discardableResult
@inline(__always)
private func rackMeasureLevels(
    context: UnsafeMutablePointer<TapRenderContext>,
    buffers: UnsafeMutableAudioBufferListPointer
) -> Bool {
    var index = 0
    while index < buffers.count {
        let buffer = buffers[index]
        guard let data = buffer.mData, buffer.mDataByteSize > 0 else {
            index += 1
            continue
        }

        let samples = data.assumingMemoryBound(to: Float.self)
        let sampleCount = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
        var peakLeft: Float = 0
        var peakRight: Float = 0
        var vuSumLeft: Float = 0
        var vuSumRight: Float = 0
        var vuCountLeft: UInt32 = 0
        var vuCountRight: UInt32 = 0

        // Accumulated alongside the peaks purely to detect a poisoned buffer.
        // A comparison against NaN is always false, so NaN never *becomes* the
        // peak and inspecting the peak afterwards would never see it. Addition
        // does propagate it — as it does an infinity — so one test on the
        // running total at the end of the buffer catches both, at the cost of
        // a single add per sample and no branch in the inner loop.
        var magnitudeSum: Float = 0

        if buffer.mNumberChannels >= 2 {
            let stride = Int(buffer.mNumberChannels)
            var i = 0
            while i + 1 < sampleCount {
                let left = abs(samples[i])
                let right = abs(samples[i + 1])
                magnitudeSum += left + right
                if left > peakLeft { peakLeft = left }
                if right > peakRight { peakRight = right }
                vuSumLeft += left
                vuSumRight += right
                vuCountLeft &+= 1
                vuCountRight &+= 1
                // The meters describe L/R. Still check any additional
                // channels for nonfinite samples before they reach the DAC.
                let end = min(i + stride, sampleCount)
                var extra = i + 2
                while extra < end {
                    guard samples[extra].isFinite else { return false }
                    extra += 1
                }
                i += stride
            }
            if i < sampleCount, !samples[i].isFinite { return false }
        } else {
            var peak: Float = 0
            var vuSum: Float = 0
            var vuCount: UInt32 = 0
            var i = 0
            while i < sampleCount {
                let magnitude = abs(samples[i])
                magnitudeSum += magnitude
                if magnitude > peak { peak = magnitude }
                vuSum += magnitude
                vuCount &+= 1
                i += 1
            }
            if index % 2 == 1 {
                peakRight = peak
                vuSumRight = vuSum
                vuCountRight = vuCount
            } else {
                peakLeft = peak
                vuSumLeft = vuSum
                vuCountLeft = vuCount
            }
        }

        guard magnitudeSum.isFinite else { return false }

        rackPublishLevel(
            peak: peakLeft, sum: vuSumLeft, count: UInt64(vuCountLeft),
            peakBits: &context.pointee.peakLeftBits,
            magnitude: &context.pointee.localMeterTotals.leftMagnitude,
            sampleCount: &context.pointee.localMeterTotals.leftCount
        )
        rackPublishLevel(
            peak: peakRight, sum: vuSumRight, count: UInt64(vuCountRight),
            peakBits: &context.pointee.peakRightBits,
            magnitude: &context.pointee.localMeterTotals.rightMagnitude,
            sampleCount: &context.pointee.localMeterTotals.rightCount
        )

        index += 1
    }
    return true
}

/// Accumulate the sums a phase-correlation coefficient needs: Σ(L·R),
/// Σ(L²), Σ(R²).
///
/// A separate fallback pass for layouts with unequal planes or buffers that
/// the fused stereo pass cannot use. Peak and VU are per-channel quantities,
/// while correlation needs both channels of
/// the *same frame* multiplied together, which means the interleaved buffer
/// (one buffer, both channels side by side) and the deinterleaved layout
/// (two one-channel buffers, paired up) have to be walked differently —
/// exactly the distinction `rackProcessReverb` already draws, for the same
/// reason: a stereo effect needs a channel's partner on every sample. Same
/// "even buffers are left, odd are right" pairing here, reused rather than
/// reinvented.
@inline(__always)
private func rackMeasureCorrelation(
    context: UnsafeMutablePointer<TapRenderContext>,
    buffers: UnsafeMutableAudioBufferListPointer
) {
    var sumLR: Float = 0
    var sumLL: Float = 0
    var sumRR: Float = 0

    var index = 0
    while index < buffers.count {
        let buffer = buffers[index]
        guard let data = buffer.mData, buffer.mDataByteSize > 0 else {
            index += 1
            continue
        }
        let samples = data.assumingMemoryBound(to: Float.self)
        let channels = Int(max(buffer.mNumberChannels, 1))
        let frameCount = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)

        if channels >= 2 {
            // Interleaved: both channels of a frame sit side by side.
            var frame = 0
            while frame < frameCount {
                let leftIndex = frame * channels
                let left = samples[leftIndex]
                let right = samples[leftIndex + 1]
                sumLR += left * right
                sumLL += left * left
                sumRR += right * right
                frame += 1
            }
        } else if index % 2 == 0, index + 1 < buffers.count {
            // Deinterleaved: even buffers are left, odd are right. A buffer
            // with no partner (an odd channel count) contributes nothing
            // rather than being paired with the wrong stream.
            let rightBuffer = buffers[index + 1]
            guard let rightData = rightBuffer.mData, rightBuffer.mDataByteSize > 0 else {
                index += 1
                continue
            }
            let rightSamples = rightData.assumingMemoryBound(to: Float.self)
            // Bounded by the shorter of the pair, the same reason
            // `rackWalkStereoPairs` bounds its own walk: a read past the end is
            // a read of whatever the allocator left there, and it would land in
            // a correlation sum the phase meter presents as fact.
            let pairedFrames = min(
                frameCount, Int(rightBuffer.mDataByteSize) / MemoryLayout<Float>.size
            )
            var frame = 0
            while frame < pairedFrames {
                let left = samples[frame]
                let right = rightSamples[frame]
                sumLR += left * right
                sumLL += left * left
                sumRR += right * right
                frame += 1
            }
            index += 1
        }

        index += 1
    }

    // The same poisoned-buffer guard `rackMeasureLevels` applies to its own
    // sums: a fault is caught and silenced there before this pass ever runs
    // on the same buffers, but a belt-and-braces check costs one branch and
    // means this function is safe to call on its own too.
    guard sumLR.isFinite, sumLL.isFinite, sumRR.isFinite else { return }

    context.pointee.localMeterTotals.lr += Double(sumLR)
    context.pointee.localMeterTotals.ll += Double(sumLL)
    context.pointee.localMeterTotals.rr += Double(sumRR)
}

/// Publish a peak and accumulate the VU data locally, ready for the single
/// versioned meter commit at the end of the render.
@inline(__always)
private func rackPublishLevel(
    peak: Float,
    sum: Float,
    count: UInt64,
    peakBits: UnsafeMutablePointer<RackAtomicU32>,
    magnitude: inout Double,
    sampleCount: inout UInt64
) {
    if peak > 0 { rack_u32_store_max(peakBits, peak.bitPattern) }
    magnitude += Double(sum)
    sampleCount &+= count
}
