import CoreAudio
import Darwin
import Foundation
import RackRealtime

@testable import AppCore
@testable import AudioCore

/// Regression suites for Stage 1 and Stage 2 power-efficiency and performance
/// optimizations across DSP, rings, frequency response, routing, meters, and persistence.
func runPowerAndSpeedTests() {
    let sampleRate = 48_000.0

    // MARK: - Local helpers

    func makeRenderContext(sampleRate: Double) -> UnsafeMutablePointer<TapRenderContext> {
        let context = UnsafeMutablePointer<TapRenderContext>.allocate(capacity: 1)
        context.initialize(to: TapRenderContext())
        context.pointee.sampleRate = sampleRate
        context.pointee.dsp.smoothingCoefficient =
            DSPRenderState.smoothingCoefficient(forSampleRate: sampleRate)
        context.pointee.reverbSend.crossfadeCoefficient =
            Reverb.crossfadeCoefficient(forSampleRate: sampleRate)
        context.pointee.delaySend.crossfadeCoefficient =
            Delay.crossfadeCoefficient(forSampleRate: sampleRate)
        return context
    }

    func freeRenderContext(_ context: UnsafeMutablePointer<TapRenderContext>) {
        context.pointee.reverb.free()
        context.pointee.delay.free()
        context.deinitialize(count: 1)
        context.deallocate()
    }

    func renderInterleaved(
        context: UnsafeMutablePointer<TapRenderContext>,
        input: [Float]
    ) -> [Float] {
        let byteCount = UInt32(input.count * MemoryLayout<Float>.size)
        let inputStorage = UnsafeMutablePointer<Float>.allocate(capacity: input.count)
        defer { inputStorage.deallocate() }
        let outputStorage = UnsafeMutablePointer<Float>.allocate(capacity: input.count)
        defer { outputStorage.deallocate() }
        input.withUnsafeBufferPointer { source in
            _ = memcpy(inputStorage, source.baseAddress!, Int(byteCount))
        }
        let inputList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(inputList.unsafeMutablePointer) }
        let outputList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(outputList.unsafeMutablePointer) }
        inputList[0] = AudioBuffer(
            mNumberChannels: 2, mDataByteSize: byteCount, mData: inputStorage
        )
        outputList[0] = AudioBuffer(
            mNumberChannels: 2, mDataByteSize: byteCount, mData: outputStorage
        )
        rackRender(
            context: context,
            input: UnsafePointer(inputList.unsafeMutablePointer),
            output: outputList.unsafeMutablePointer
        )
        var output = [Float](repeating: 0, count: input.count)
        output.withUnsafeMutableBufferPointer { destination in
            _ = memcpy(destination.baseAddress!, outputStorage, Int(byteCount))
        }
        return output
    }

    func allBitIdentical(_ actual: [Float], _ expected: [Float]) -> Bool {
        guard actual.count == expected.count else { return false }
        for index in actual.indices where actual[index].bitPattern != expected[index].bitPattern {
            return false
        }
        return true
    }

    func makePatternBuffer(frameCount: Int) -> [Float] {
        let pattern: [Float] = [
            -0.0,
            0.0,
            Float.leastNormalMagnitude,
            -Float.leastNormalMagnitude,
            1e-20,
            -1e-20,
            0.25,
            -0.5,
        ]
        var samples = [Float](repeating: 0, count: frameCount * 2)
        for index in samples.indices {
            samples[index] = pattern[index % pattern.count]
        }
        return samples
    }

    func poisonReverbBuffers(_ voice: inout ReverbVoiceState) {
        let sentinels: [Float] = [.nan, .infinity, -.infinity, -999.0]
        func poisonLine(_ line: inout ReverbLineState) {
            for index in 0..<Int(line.capacity) {
                line.buffer[index] = sentinels[index % sentinels.count]
            }
            line.dampState = 123.5
        }
        func poisonPreDelay(_ state: inout ReverbPreDelayState) {
            for index in 0..<Int(state.capacity) {
                state.buffer[index] = sentinels[index % sentinels.count]
            }
        }
        poisonLine(&voice.leftLines.0)
        poisonLine(&voice.leftLines.1)
        poisonLine(&voice.leftLines.2)
        poisonLine(&voice.leftLines.3)
        poisonLine(&voice.rightLines.0)
        poisonLine(&voice.rightLines.1)
        poisonLine(&voice.rightLines.2)
        poisonLine(&voice.rightLines.3)
        poisonPreDelay(&voice.leftPreDelay)
        poisonPreDelay(&voice.rightPreDelay)
    }

    func poisonDelayBuffers(_ voice: inout DelayVoiceState) {
        let sentinels: [Float] = [.nan, .infinity, -.infinity, -888.0]
        func poisonLine(_ line: inout DelayLineState) {
            for index in 0..<Int(line.capacity) {
                line.buffer[index] = sentinels[index % sentinels.count]
            }
            line.dampState = 42.0
        }
        poisonLine(&voice.left)
        poisonLine(&voice.right)
    }

    // MARK: - 1. EQ active-section skip & active-to-flat transition

    Check.suite("Power & Speed — EQ flat null test preserves exact bit patterns") {
        let frameCount = 256
        let patternStereo = makePatternBuffer(frameCount: frameCount)
        let patternMono = Array(patternStereo.prefix(frameCount))

        // Direct `rackProcessChannel` check.
        let publisher = ParameterPublisher()
        publisher.publish(.flat, sampleRate: sampleRate)
        let block = rackAcquireBlock(exchange: publisher.exchange, slots: publisher.slots)
        Check.equal(block.pointee.activeSectionCount, 0, "flat parameters have zero active EQ sections")

        var filters = DSPRenderState.ChannelFilters()
        var gain: Float = 1
        var monoOutput = patternMono
        monoOutput.withUnsafeMutableBufferPointer { buffer in
            withUnsafeMutablePointer(to: &filters) { channel in
                rackProcessChannel(
                    samples: buffer.baseAddress!,
                    frameCount: frameCount,
                    stride: 1,
                    channel: channel,
                    block: block,
                    gain: &gain,
                    targetGain: block.pointee.outputGain * block.pointee.leftGain,
                    smoothing: DSPRenderState.smoothingCoefficient(forSampleRate: sampleRate)
                )
            }
        }
        Check.isTrue(
            allBitIdentical(monoOutput, patternMono),
            "rackProcessChannel preserves exact bitPattern including -0.0 and small normal floats"
        )

        // Full `rackRender` check.
        let context = makeRenderContext(sampleRate: sampleRate)
        defer { freeRenderContext(context) }
        context.pointee.exchange = publisher.exchange
        context.pointee.slots = publisher.slots

        let rendered = renderInterleaved(context: context, input: patternStereo)
        Check.isTrue(
            allBitIdentical(rendered, patternStereo),
            "rackRender preserves exact bitPattern on flat parameters"
        )
    }

    Check.suite("Power & Speed — EQ active-to-flat drains DF2T state and restores bit transparency") {
        let frameCount = 512
        let smoothing = DSPRenderState.smoothingCoefficient(forSampleRate: sampleRate)

        // Subcase A: direct `rackProcessChannel` without headroom gain changes isolates DF2T draining.
        var boostedNoHeadroom = DSPParameters.flat
        boostedNoHeadroom.bandGains[5] = 12
        boostedNoHeadroom.isHeadroomCompensationEnabled = false

        let directPublisher = ParameterPublisher()
        directPublisher.publish(boostedNoHeadroom, sampleRate: sampleRate)
        var block = rackAcquireBlock(exchange: directPublisher.exchange, slots: directPublisher.slots)

        var filters = DSPRenderState.ChannelFilters()
        var gain: Float = 1
        let tone = (0..<frameCount).map { frame in
            Float(0.25 * sin(2 * .pi * 1000 * Double(frame) / sampleRate))
        }
        for _ in 0..<8 {
            var buffer = tone
            buffer.withUnsafeMutableBufferPointer { ptr in
                withUnsafeMutablePointer(to: &filters) { channel in
                    rackProcessChannel(
                        samples: ptr.baseAddress!,
                        frameCount: frameCount,
                        stride: 1,
                        channel: channel,
                        block: block,
                        gain: &gain,
                        targetGain: block.pointee.outputGain * block.pointee.leftGain,
                        smoothing: smoothing
                    )
                }
            }
        }
        let sectionIndex = DSPChain.eqSectionStart + 5
        let charged = withUnsafeMutablePointer(to: &filters) {
            $0.filtersBuffer[sectionIndex].hasResidualState
        }
        Check.isTrue(charged, "boosted band charges DF2T filter state")

        directPublisher.publish(.flat, sampleRate: sampleRate)
        block = rackAcquireBlock(exchange: directPublisher.exchange, slots: directPublisher.slots)

        var drainBuffer = [Float](repeating: 0, count: frameCount)
        drainBuffer.withUnsafeMutableBufferPointer { ptr in
            withUnsafeMutablePointer(to: &filters) { channel in
                rackProcessChannel(
                    samples: ptr.baseAddress!,
                    frameCount: frameCount,
                    stride: 1,
                    channel: channel,
                    block: block,
                    gain: &gain,
                    targetGain: block.pointee.outputGain * block.pointee.leftGain,
                    smoothing: smoothing
                )
            }
        }
        Check.isTrue(drainBuffer.allSatisfy(\.isFinite), "drained output stays finite")
        Check.equal(filters.drainingSections, 0, "DF2T draining finishes within two frames")
        let residualAfterDrain = withUnsafeMutablePointer(to: &filters) {
            $0.filtersBuffer[sectionIndex].hasResidualState
        }
        Check.isTrue(!residualAfterDrain, "drained section state clears completely")
        let tailZero = drainBuffer[2...].allSatisfy { $0 == 0 }
        Check.isTrue(tailZero, "no stale filter resonance leaks past the two-sample DF2T drain")

        let probeMono = Array(makePatternBuffer(frameCount: frameCount).prefix(frameCount))
        var postDrain = probeMono
        postDrain.withUnsafeMutableBufferPointer { ptr in
            withUnsafeMutablePointer(to: &filters) { channel in
                rackProcessChannel(
                    samples: ptr.baseAddress!,
                    frameCount: frameCount,
                    stride: 1,
                    channel: channel,
                    block: block,
                    gain: &gain,
                    targetGain: block.pointee.outputGain * block.pointee.leftGain,
                    smoothing: smoothing
                )
            }
        }
        Check.isTrue(
            allBitIdentical(postDrain, probeMono),
            "subsequent buffer after drain is exact bitPattern transparent"
        )

        // Subcase B: full `rackRender` transition from default boosted EQ back to `.flat`.
        var boostedDefault = DSPParameters.flat
        boostedDefault.bandGains[5] = 12
        let renderPublisher = ParameterPublisher()
        renderPublisher.publish(boostedDefault, sampleRate: sampleRate)
        let context = makeRenderContext(sampleRate: sampleRate)
        defer { freeRenderContext(context) }
        context.pointee.exchange = renderPublisher.exchange
        context.pointee.slots = renderPublisher.slots

        let chunkFrames = 1024
        for buffer in 0..<10 {
            let chunk = makeTone(
                frequency: 1000,
                frames: chunkFrames,
                startFrame: buffer * chunkFrames,
                amplitude: 0.25
            )
            _ = renderInterleaved(context: context, input: chunk)
        }

        renderPublisher.publish(.flat, sampleRate: sampleRate)
        let silentChunk = [Float](repeating: 0, count: chunkFrames * 2)
        var allFinite = true
        var sawStaleResonance = false
        for buffer in 0..<16 {
            let out = renderInterleaved(context: context, input: silentChunk)
            if !out.allSatisfy(\.isFinite) { allFinite = false }
            let startSample = buffer == 0 ? 4 : 0
            for index in startSample..<out.count where out[index] != 0 {
                sawStaleResonance = true
            }
        }
        Check.isTrue(allFinite, "full rackRender active-to-flat transition stays finite")
        Check.isTrue(!sawStaleResonance, "full rackRender produces no stale filter resonance after draining")

        let probeStereo = makePatternBuffer(frameCount: chunkFrames)
        let transparent = renderInterleaved(context: context, input: probeStereo)
        Check.isTrue(
            allBitIdentical(transparent, probeStereo),
            "rackRender returns to exact bitPattern transparency once drained and settled"
        )
    }

    // MARK: - 2. Smoother convergence snap (Width and disabled Limiter)

    Check.suite("Power & Speed — Width and disabled Limiter smoothers converge to exact unity") {
        // Width ramping from 0.5 toward 1.0 at 48 kHz.
        do {
            let publisher = ParameterPublisher()
            publisher.publish(.flat, sampleRate: sampleRate)
            let block = rackAcquireBlock(exchange: publisher.exchange, slots: publisher.slots)
            let context = makeRenderContext(sampleRate: sampleRate)
            defer { freeRenderContext(context) }
            context.pointee.widthGain = 0.5

            let frames = 1024
            let sampleCount = frames * 2
            let storage = UnsafeMutablePointer<Float>.allocate(capacity: sampleCount)
            defer { storage.deallocate() }
            let list = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(list.unsafeMutablePointer) }
            let bytes = UInt32(sampleCount * MemoryLayout<Float>.size)

            for _ in 0..<24 {
                for frame in 0..<frames {
                    storage[frame * 2] = 0.3
                    storage[frame * 2 + 1] = -0.2
                }
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: bytes, mData: storage)
                rackProcessWidth(
                    context: context,
                    block: block,
                    buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
                )
            }
            Check.equal(
                context.pointee.widthGain.bitPattern,
                Float(1.0).bitPattern,
                "widthGain settles to exact 1.0 at 48 kHz instead of stalling"
            )

            let pattern = makePatternBuffer(frameCount: frames)
            pattern.withUnsafeBufferPointer { _ = memcpy(storage, $0.baseAddress!, Int(bytes)) }
            list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: bytes, mData: storage)
            rackProcessWidth(
                context: context,
                block: block,
                buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
            )
            let after = Array(UnsafeBufferPointer(start: storage, count: sampleCount))
            Check.isTrue(
                allBitIdentical(after, pattern),
                "settled widthGain == 1.0 skips mid/side processing bit-identically"
            )
        }

        // Disabled limiter ramping from 0.5 toward 1.0 at 48 kHz and 192 kHz.
        let limiterCases: [(rate: Double, releaseMs: Double, frames: Int, buffers: Int, label: String)] = [
            (48_000, Limiter.defaultReleaseMilliseconds, 1024, 64, "48 kHz default release"),
            (192_000, Limiter.defaultReleaseMilliseconds, 4096, 50, "192 kHz default release"),
            (192_000, Limiter.releaseRangeMilliseconds.upperBound, 4096, 160, "192 kHz 500 ms release"),
        ]
        for entry in limiterCases {
            var parameters = DSPParameters.flat
            parameters.isLimiterEnabled = false
            parameters.limiterReleaseMilliseconds = entry.releaseMs

            let publisher = ParameterPublisher()
            publisher.publish(parameters, sampleRate: entry.rate)
            let block = rackAcquireBlock(exchange: publisher.exchange, slots: publisher.slots)
            let context = makeRenderContext(sampleRate: entry.rate)
            defer { freeRenderContext(context) }
            context.pointee.limiterGain = 0.5

            let sampleCount = entry.frames * 2
            let storage = UnsafeMutablePointer<Float>.allocate(capacity: sampleCount)
            defer { storage.deallocate() }
            let list = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(list.unsafeMutablePointer) }
            let bytes = UInt32(sampleCount * MemoryLayout<Float>.size)

            for _ in 0..<entry.buffers {
                for frame in 0..<entry.frames {
                    storage[frame * 2] = 0.25
                    storage[frame * 2 + 1] = -0.25
                }
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: bytes, mData: storage)
                rackProcessLimiter(
                    context: context,
                    block: block,
                    buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
                )
            }
            Check.equal(
                context.pointee.limiterGain.bitPattern,
                Float(1.0).bitPattern,
                "disabled limiter settles to exact 1.0 (\(entry.label))"
            )
            Check.equal(
                context.limiterReductionDecibels, 0,
                "limiter reduction meter resets to 0 (\(entry.label))"
            )

            let pattern = makePatternBuffer(frameCount: entry.frames)
            pattern.withUnsafeBufferPointer { _ = memcpy(storage, $0.baseAddress!, Int(bytes)) }
            list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: bytes, mData: storage)
            rackProcessLimiter(
                context: context,
                block: block,
                buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
            )
            let after = Array(UnsafeBufferPointer(start: storage, count: sampleCount))
            Check.isTrue(
                allBitIdentical(after, pattern),
                "settled disabled limiter skips processing bit-identically (\(entry.label))"
            )
        }
    }

    // MARK: - 3. Compressor fast paths

    Check.suite("Power & Speed — Compressor fast paths") {
        // Below-knee signal with active compressor produces exact makeup gain and 0 dB reduction.
        do {
            var parameters = DSPParameters.flat
            parameters.isCompressorEnabled = true
            parameters.compressorThresholdDecibels = -12
            parameters.compressorRatio = 4
            parameters.compressorAttackMilliseconds = 5
            parameters.compressorReleaseMilliseconds = 50
            parameters.compressorMakeupDecibels = 6

            let publisher = ParameterPublisher()
            publisher.publish(parameters, sampleRate: sampleRate)
            let block = rackAcquireBlock(exchange: publisher.exchange, slots: publisher.slots)
            let context = makeRenderContext(sampleRate: sampleRate)
            defer { freeRenderContext(context) }

            let frames = 512
            let sampleCount = frames * 2
            let bytes = UInt32(sampleCount * MemoryLayout<Float>.size)
            let storage = UnsafeMutablePointer<Float>.allocate(capacity: sampleCount)
            defer { storage.deallocate() }
            let list = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(list.unsafeMutablePointer) }

            let belowKneeLevelsDecibels: [Float] = [-24, -16, -15.02]
            let makeupGain = Float(pow(10.0, 6.0 / 20.0))

            for levelDb in belowKneeLevelsDecibels {
                let targetReduction = rackCompressorTargetReduction(
                    detectorDecibels: levelDb,
                    coefficients: block.pointee.compressor
                )
                Check.equal(
                    targetReduction, 0,
                    "rackCompressorTargetReduction is 0 below knee at \(levelDb) dBFS"
                )

                let amplitude = Float(pow(10.0, Double(levelDb) / 20.0))
                var input = [Float](repeating: 0, count: sampleCount)
                var expected = [Float](repeating: 0, count: sampleCount)
                for frame in 0..<frames {
                    let phase = 2 * .pi * 440 * Double(frame) / sampleRate
                    let sample = amplitude * Float(sin(phase))
                    input[frame * 2] = sample
                    input[frame * 2 + 1] = -sample
                    expected[frame * 2] = sample * makeupGain
                    expected[frame * 2 + 1] = (-sample) * makeupGain
                }
                input.withUnsafeBufferPointer { _ = memcpy(storage, $0.baseAddress!, Int(bytes)) }
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: bytes, mData: storage)
                rackProcessCompressor(
                    context: context,
                    block: block,
                    buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
                )

                let output = Array(UnsafeBufferPointer(start: storage, count: sampleCount))
                Check.isTrue(
                    allBitIdentical(output, expected),
                    "below-knee signal at \(levelDb) dBFS receives exact makeup gain"
                )
                Check.equal(
                    context.compressorReductionDecibels, 0,
                    "compressorReductionDecibels matches 0 below knee at \(levelDb) dBFS"
                )
            }
        }

        // Ratio 1.0 starting from an active reduction envelope releases smoothly to exact makeup gain.
        do {
            var active = DSPParameters.flat
            active.isCompressorEnabled = true
            active.compressorThresholdDecibels = -18
            active.compressorRatio = 8
            active.compressorAttackMilliseconds = 1
            active.compressorReleaseMilliseconds = 20
            active.compressorMakeupDecibels = 6

            let publisher = ParameterPublisher()
            publisher.publish(active, sampleRate: sampleRate)
            var block = rackAcquireBlock(exchange: publisher.exchange, slots: publisher.slots)
            let context = makeRenderContext(sampleRate: sampleRate)
            defer { freeRenderContext(context) }

            let frames = 1024
            let sampleCount = frames * 2
            let bytes = UInt32(sampleCount * MemoryLayout<Float>.size)
            let storage = UnsafeMutablePointer<Float>.allocate(capacity: sampleCount)
            defer { storage.deallocate() }
            let list = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(list.unsafeMutablePointer) }

            func fillTone(frames: Int) -> [Float] {
                var samples = [Float](repeating: 0, count: frames * 2)
                for frame in 0..<frames {
                    let value = Float(0.5 * sin(2 * .pi * 400 * Double(frame) / sampleRate))
                    samples[frame * 2] = value
                    samples[frame * 2 + 1] = value
                }
                return samples
            }

            let loudTone = fillTone(frames: frames)
            for _ in 0..<10 {
                loudTone.withUnsafeBufferPointer { _ = memcpy(storage, $0.baseAddress!, Int(bytes)) }
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: bytes, mData: storage)
                rackProcessCompressor(
                    context: context,
                    block: block,
                    buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
                )
            }
            let initialReduction = context.compressorReductionDecibels
            Check.isTrue(
                initialReduction > 5,
                "active compressor builds reduction envelope before switching to 1:1 (got \(initialReduction) dB)"
            )

            var unityRatio = active
            unityRatio.compressorRatio = 1.0
            publisher.publish(unityRatio, sampleRate: sampleRate)
            block = rackAcquireBlock(exchange: publisher.exchange, slots: publisher.slots)

            // Short buffer right after switch verifies gradual release rather than a hard step.
            let shortFrames = 64
            let shortCount = shortFrames * 2
            let shortBytes = UInt32(shortCount * MemoryLayout<Float>.size)
            let shortTone = fillTone(frames: shortFrames)
            shortTone.withUnsafeBufferPointer { _ = memcpy(storage, $0.baseAddress!, Int(shortBytes)) }
            list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: shortBytes, mData: storage)
            rackProcessCompressor(
                context: context,
                block: block,
                buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
            )
            let midReleaseReduction = context.compressorReductionDecibels
            Check.isTrue(
                midReleaseReduction > 0 && midReleaseReduction < initialReduction,
                "ratio 1.0 releases active envelope smoothly (mid-release \(midReleaseReduction) dB)"
            )

            for _ in 0..<20 {
                loudTone.withUnsafeBufferPointer { _ = memcpy(storage, $0.baseAddress!, Int(bytes)) }
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: bytes, mData: storage)
                rackProcessCompressor(
                    context: context,
                    block: block,
                    buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
                )
            }
            Check.equal(
                context.pointee.compressorEnvelopeDb, 0,
                "ratio 1.0 snaps released envelope cleanly to 0"
            )
            Check.equal(
                context.compressorReductionDecibels, 0,
                "reduction readout reaches exact 0"
            )

            let makeupGain = Float(pow(10.0, 6.0 / 20.0))
            let expected = loudTone.map { $0 * makeupGain }
            loudTone.withUnsafeBufferPointer { _ = memcpy(storage, $0.baseAddress!, Int(bytes)) }
            list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: bytes, mData: storage)
            rackProcessCompressor(
                context: context,
                block: block,
                buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
            )
            let settledOutput = Array(UnsafeBufferPointer(start: storage, count: sampleCount))
            Check.isTrue(
                allBitIdentical(settledOutput, expected),
                "settled ratio 1.0 compressor applies exact makeup gain"
            )
        }
    }

    // MARK: - 4. Reverb & Delay zero-bulk-clear unwrittenSlots

    Check.suite("Power & Speed — Reverb unwrittenSlots blocks poisoned buffers and keeps pre-delay timing") {
        var voice = ReverbVoiceState.allocate()
        defer { voice.free() }

        let hall = ReverbCoefficients.compile(
            preset: .hall, wetAmount: 1, isEnabled: true, sampleRate: sampleRate
        )
        voice.reconfigure(to: hall)
        _ = voice.process(inputLeft: 1, inputRight: 1)
        poisonReverbBuffers(&voice)
        voice.silence()

        var cleanSilence = true
        for _ in 0..<4000 {
            let (left, right) = voice.process(inputLeft: 0, inputRight: 0)
            if !left.isFinite || !right.isFinite || left != 0 || right != 0 {
                cleanSilence = false
                break
            }
        }
        Check.isTrue(cleanSilence, "ReverbVoiceState.silence() never leaks poisoned or pre-reset samples")

        let expectedLeft = Int(hall.preDelaySamples) + Int(hall.lineSamplesLeft.0)
        let expectedRight = Int(hall.preDelaySamples) + Int(hall.lineSamplesRight.0)
        var leftArrival: Int?
        var rightArrival: Int?
        var impulseFinite = true
        for sample in 0...(expectedRight + 10) {
            let input: Float = sample == 0 ? 1 : 0
            let (left, right) = voice.process(inputLeft: input, inputRight: input)
            if !left.isFinite || !right.isFinite { impulseFinite = false }
            if leftArrival == nil, left != 0 { leftArrival = sample }
            if rightArrival == nil, right != 0 { rightArrival = sample }
        }
        Check.isTrue(impulseFinite, "post-silence impulse stays finite")
        Check.equal(leftArrival, expectedLeft, "post-silence reverb left arrives at exact pre-delay + line 0")
        Check.equal(rightArrival, expectedRight, "post-silence reverb right arrives at exact pre-delay + line 0")

        // Switch from Stadium (largest room) with poisoned buffers to shorter Jazz Club via reconfigure.
        let stadium = ReverbCoefficients.compile(
            preset: .stadium, wetAmount: 1, isEnabled: true, sampleRate: sampleRate
        )
        let jazzClub = ReverbCoefficients.compile(
            preset: .jazzClub, wetAmount: 1, isEnabled: true, sampleRate: sampleRate
        )
        voice.reconfigure(to: stadium)
        poisonReverbBuffers(&voice)
        voice.reconfigure(to: jazzClub)

        var cleanReconfigure = true
        for _ in 0..<3000 {
            let (left, right) = voice.process(inputLeft: 0, inputRight: 0)
            if !left.isFinite || !right.isFinite || left != 0 || right != 0 {
                cleanReconfigure = false
                break
            }
        }
        Check.isTrue(cleanReconfigure, "ReverbVoiceState.reconfigure() never leaks prior poisoned slots")

        let jazzLeft = Int(jazzClub.preDelaySamples) + Int(jazzClub.lineSamplesLeft.0)
        let jazzRight = Int(jazzClub.preDelaySamples) + Int(jazzClub.lineSamplesRight.0)
        var jazzLeftArrival: Int?
        var jazzRightArrival: Int?
        for sample in 0...(jazzRight + 10) {
            let input: Float = sample == 0 ? 1 : 0
            let (left, right) = voice.process(inputLeft: input, inputRight: input)
            if jazzLeftArrival == nil, left != 0 { jazzLeftArrival = sample }
            if jazzRightArrival == nil, right != 0 { jazzRightArrival = sample }
        }
        Check.equal(jazzLeftArrival, jazzLeft, "reconfigured reverb left matches Jazz Club pre-delay + line 0")
        Check.equal(jazzRightArrival, jazzRight, "reconfigured reverb right matches Jazz Club pre-delay + line 0")
    }

    Check.suite("Power & Speed — Delay unwrittenSlots blocks poisoned buffers and keeps repeat timing") {
        var voice = DelayVoiceState.allocate()
        defer { voice.free() }

        let slapback = DelayCoefficients.compile(
            preset: .slapback, wetAmount: 1, isEnabled: true, sampleRate: sampleRate
        )
        voice.reconfigure(to: slapback)
        poisonDelayBuffers(&voice)
        voice.silence()

        var cleanSilence = true
        for _ in 0..<(Int(slapback.leftLineSamples) * 2) {
            let (left, right) = voice.process(inputLeft: 0, inputRight: 0)
            if !left.isFinite || !right.isFinite || left != 0 || right != 0 {
                cleanSilence = false
                break
            }
        }
        Check.isTrue(cleanSilence, "DelayVoiceState.silence() never leaks poisoned or pre-reset samples")

        var leftRepeat: Int?
        var rightRepeat: Int?
        for sample in 0...(Int(slapback.leftLineSamples) + 10) {
            let input: Float = sample == 0 ? 1 : 0
            let (left, right) = voice.process(inputLeft: input, inputRight: input)
            if leftRepeat == nil, left != 0 { leftRepeat = sample }
            if rightRepeat == nil, right != 0 { rightRepeat = sample }
        }
        Check.equal(leftRepeat, Int(slapback.leftLineSamples), "post-silence slapback left lands at exact sample")
        Check.equal(rightRepeat, Int(slapback.rightLineSamples), "post-silence slapback right lands at exact sample")

        // Switch from Dub with poisoned buffers to Ping-Pong via reconfigure.
        let dub = DelayCoefficients.compile(
            preset: .dub, wetAmount: 1, isEnabled: true, sampleRate: sampleRate
        )
        let pingPong = DelayCoefficients.compile(
            preset: .pingPong, wetAmount: 1, isEnabled: true, sampleRate: sampleRate
        )
        voice.reconfigure(to: dub)
        poisonDelayBuffers(&voice)
        voice.reconfigure(to: pingPong)

        var cleanReconfigure = true
        for _ in 0..<(Int(pingPong.rightLineSamples) + 500) {
            let (left, right) = voice.process(inputLeft: 0, inputRight: 0)
            if !left.isFinite || !right.isFinite || left != 0 || right != 0 {
                cleanReconfigure = false
                break
            }
        }
        Check.isTrue(cleanReconfigure, "DelayVoiceState.reconfigure() never leaks poisoned slots")

        var pingLeft: Int?
        var pingRight: Int?
        for sample in 0...(Int(pingPong.rightLineSamples) + 10) {
            let input: Float = sample == 0 ? 1 : 0
            let (left, right) = voice.process(inputLeft: input, inputRight: input)
            if pingLeft == nil, left != 0 { pingLeft = sample }
            if pingRight == nil, right != 0 { pingRight = sample }
        }
        Check.equal(pingLeft, Int(pingPong.leftLineSamples), "reconfigured ping-pong left lands at exact sample")
        Check.equal(pingRight, Int(pingPong.rightLineSamples), "reconfigured ping-pong right lands at exact sample")
    }

    Check.suite("Power & Speed — rackRender requestReset() clears reverb and delay tails and preserves timing") {
        var parameters = DSPParameters.flat
        parameters.isReverbEnabled = true
        parameters.reverbPreset = .jazzClub
        parameters.reverbWetAmount = 1
        parameters.isDelayEnabled = true
        parameters.delayPreset = .slapback
        parameters.delayWetAmount = 1
        parameters.isLimiterEnabled = false

        let publisher = ParameterPublisher()
        publisher.publish(parameters, sampleRate: sampleRate)
        let context = makeRenderContext(sampleRate: sampleRate)
        defer { freeRenderContext(context) }
        context.pointee.exchange = publisher.exchange
        context.pointee.slots = publisher.slots

        let frames = 2048
        for buffer in 0..<12 {
            _ = renderInterleaved(
                context: context,
                input: makeTone(frequency: 330, frames: frames, startFrame: buffer * frames, amplitude: 0.4)
            )
        }

        context.requestReset()
        let silence = [Float](repeating: 0, count: frames * 2)
        var allZeroAndFinite = true
        for _ in 0..<4 {
            let out = renderInterleaved(context: context, input: silence)
            for sample in out where !sample.isFinite || sample != 0 {
                allZeroAndFinite = false
            }
        }
        Check.isTrue(allZeroAndFinite, "requestReset() prevents pre-reset reverb/delay energy from leaking")
        Check.equal(context.dspFaults, 0, "no DSP faults during reset")
        Check.isTrue(!context.isBypassed, "panic bypass stays unarmed")

        // Verify fresh impulse first-repeat timing through rackRender after reset.
        parameters.isReverbEnabled = false
        parameters.reverbWetAmount = 0
        publisher.publish(parameters, sampleRate: sampleRate)
        for _ in 0..<4 {
            _ = renderInterleaved(context: context, input: silence)
        }

        context.requestReset()
        let expectedDelaySample = Delay.lineSamples(
            milliseconds: DelayPreset.slapback.design.leftDelayMilliseconds,
            sampleRate: sampleRate
        )
        var impulseInput = [Float](repeating: 0, count: frames * 2)
        impulseInput[0] = 0.5
        impulseInput[1] = 0.5

        var trace: [Float] = []
        trace.reserveCapacity(frames * 3)
        for buffer in 0..<3 {
            let out = renderInterleaved(context: context, input: buffer == 0 ? impulseInput : silence)
            for frame in 0..<frames {
                trace.append(out[frame * 2])
            }
        }
        let preRepeatSilent = trace[1..<expectedDelaySample].allSatisfy { abs($0) < 1e-9 }
        Check.isTrue(preRepeatSilent, "no leaked energy arrives before exact slapback repeat")
        Check.isTrue(
            trace[expectedDelaySample] > 0.25,
            "fresh impulse after requestReset() produces repeat at exact sample \(expectedDelaySample)"
        )
    }

    // MARK: - 5. FrequencyResponse.sampleCurveAndHeadroom & DSPParameters.volumeAttenuationDecibels

    Check.suite("Power & Speed — FrequencyResponse.sampleCurveAndHeadroom matches reference") {
        let frequencies = FrequencyResponse.logSpacedFrequencies(count: 120)

        var boostedEQ = DSPParameters.flat
        boostedEQ.preampDecibels = -3
        boostedEQ.bandGains = [6, 0, -4, 8, 0, 12, 0, -3, 5, 0]

        var boostPlusVolume = DSPParameters.flat
        boostPlusVolume.boostDepthDecibels = DSPParameters.boostMaximumDepthDecibels
        boostPlusVolume.volume = 0.5
        boostPlusVolume.toneBassDecibels = 4
        boostPlusVolume.toneTrebleDecibels = -2

        let configs: [(name: String, parameters: DSPParameters)] = [
            ("flat", .flat),
            ("boosted EQ", boostedEQ),
            ("boost + volume", boostPlusVolume),
        ]

        for rate in [44_100.0, 48_000.0, 96_000.0, 192_000.0] {
            for config in configs {
                let response = FrequencyResponse(parameters: config.parameters, sampleRate: rate)
                let expectedMagnitudes = response.magnitudeResponse(at: frequencies)
                let expectedHeadroom = response.headroomCompensationDecibels(isEnabled: true)
                let sampled = response.sampleCurveAndHeadroom(
                    frequencies: frequencies,
                    isHeadroomEnabled: true
                )

                Check.equal(
                    sampled.magnitudesDecibels.count, expectedMagnitudes.count,
                    "\(config.name) at \(Int(rate)) Hz — point count matches"
                )
                var worstDelta = 0.0
                for index in expectedMagnitudes.indices {
                    worstDelta = max(
                        worstDelta,
                        abs(sampled.magnitudesDecibels[index] - expectedMagnitudes[index])
                    )
                }
                Check.close(
                    worstDelta, 0, tolerance: 1e-9,
                    "\(config.name) at \(Int(rate)) Hz — curve matches magnitudeResponse(at:)"
                )
                Check.close(
                    sampled.headroomDecibels, expectedHeadroom, tolerance: 1e-9,
                    "\(config.name) at \(Int(rate)) Hz — headroom matches headroomCompensationDecibels"
                )

                let disabled = response.sampleCurveAndHeadroom(
                    frequencies: frequencies,
                    isHeadroomEnabled: false
                )
                Check.equal(
                    disabled.headroomDecibels, 0,
                    "\(config.name) at \(Int(rate)) Hz — disabled headroom returns 0"
                )
            }
        }

        // Non-120 custom frequency grid fallback must still agree within 1e-9.
        let customFrequencies = FrequencyResponse.logSpacedFrequencies(count: 64)
        let response = FrequencyResponse(parameters: boostPlusVolume, sampleRate: sampleRate)
        let customSampled = response.sampleCurveAndHeadroom(
            frequencies: customFrequencies,
            isHeadroomEnabled: true
        )
        let customExpected = response.magnitudeResponse(at: customFrequencies)
        var customDelta = 0.0
        for index in customExpected.indices {
            customDelta = max(customDelta, abs(customSampled.magnitudesDecibels[index] - customExpected[index]))
        }
        Check.close(customDelta, 0, tolerance: 1e-9, "custom frequency count matches magnitudeResponse(at:)")
        Check.close(
            customSampled.headroomDecibels,
            response.headroomCompensationDecibels(isEnabled: true),
            tolerance: 1e-9,
            "custom frequency count matches headroomCompensationDecibels"
        )
    }

    Check.suite("Power & Speed — DSPParameters.volumeAttenuationDecibels stays bounded") {
        let cases: [(volume: Double, expected: Double)] = [
            (0.0, DSPParameters.boostFullCompensationDecibels),
            (0.5, DSPParameters.boostFullCompensationDecibels),
            (0.8, 9.6),
            (1.0, 0.0),
        ]
        for item in cases {
            var parameters = DSPParameters.flat
            parameters.volume = item.volume
            let attenuation = parameters.volumeAttenuationDecibels
            Check.isTrue(
                attenuation.isFinite
                    && attenuation >= 0
                    && attenuation <= DSPParameters.boostFullCompensationDecibels,
                "volume \(item.volume) stays bounded in 0...\(DSPParameters.boostFullCompensationDecibels) (got \(attenuation))"
            )
            Check.close(
                attenuation, item.expected, tolerance: 1e-9,
                "volume \(item.volume) attenuation matches expected value"
            )
        }
    }

    // MARK: - 6. AppMix.needsRebuild & MicMonitor.needsRebuild

    Check.suite("Power & Speed — MicMonitor.needsRebuild ignores disabled device/guard differences") {
        Check.isTrue(
            !MicMonitor(isEnabled: false, deviceUID: "a").needsRebuild(
                comparedTo: MicMonitor(isEnabled: false, deviceUID: "b", isFeedbackGuardEnabled: false)
            ),
            "disabled monitors differing in deviceUID and feedback guard never trigger rebuild"
        )

        let enabled = MicMonitor(isEnabled: true, deviceUID: "a", volume: 0.5, isMuted: false)
        var volumeChanged = enabled
        volumeChanged.volume = 0.9
        volumeChanged.isMuted = true
        Check.isTrue(
            !enabled.needsRebuild(comparedTo: volumeChanged),
            "volume and mute changes on an enabled monitor do not trigger rebuild"
        )
        Check.isTrue(
            enabled.needsRebuild(comparedTo: MicMonitor(isEnabled: true, deviceUID: "b")),
            "changing deviceUID while enabled triggers rebuild"
        )
        Check.isTrue(
            enabled.needsRebuild(comparedTo: MicMonitor(isEnabled: true, deviceUID: "a", isFeedbackGuardEnabled: false)),
            "toggling feedback guard while enabled triggers rebuild"
        )
        Check.isTrue(
            enabled.needsRebuild(comparedTo: MicMonitor(isEnabled: false, deviceUID: "a")),
            "toggling isEnabled triggers rebuild"
        )
    }

    Check.suite("Power & Speed — AppMix.needsRebuild & AppMix.gain(forBundleID:processID:)") {
        let safari = AppMix.Entry(bundleID: "com.apple.Safari", processID: 100, displayName: "Safari", volume: 0.5)
        let helper = AppMix.Entry(bundleID: nil, processID: 42, displayName: "Helper", volume: 0.8)
        let muted = AppMix.Entry(bundleID: "com.apple.Music", processID: 200, displayName: "Music", volume: 0.9, isMuted: true)

        let base = AppMix(entries: [safari, helper, muted])

        var levelEdited = base
        levelEdited.entries[0].volume = 0.25
        levelEdited.entries[1].isMuted = true
        levelEdited.entries[2].isMuted = false
        Check.isTrue(!base.needsRebuild(comparedTo: levelEdited), "volume and mute edits do not trigger rebuild")

        var added = base
        added.upsert(AppMix.Entry(bundleID: "com.apple.Notes", processID: 300, displayName: "Notes"))
        Check.isTrue(base.needsRebuild(comparedTo: added), "adding an entry triggers rebuild")

        var removed = base
        removed.remove(id: "com.apple.Music")
        Check.isTrue(base.needsRebuild(comparedTo: removed), "removing an entry triggers rebuild")

        let reordered = AppMix(entries: [helper, safari, muted])
        Check.isTrue(base.needsRebuild(comparedTo: reordered), "reordering entries triggers rebuild")

        Check.close(
            base.gain(forBundleID: "com.apple.Safari", processID: 999), 0.25, tolerance: 1e-9,
            "gain matches bundle ID even when PID differs"
        )
        Check.close(
            base.gain(forBundleID: "com.apple.Safari", processID: 42), 0.25, tolerance: 1e-9,
            "gain matches bundle ID before falling back to PID"
        )
        Check.close(
            base.gain(forBundleID: nil, processID: 42), 0.64, tolerance: 1e-9,
            "gain falls back to PID when bundleID is nil"
        )
        Check.close(
            base.gain(forBundleID: nil, processID: 100), 1.0, tolerance: 1e-9,
            "nil bundleID does not match a bundled entry by PID"
        )
        Check.close(
            base.gain(forBundleID: "com.apple.Music", processID: 200), 0.0, tolerance: 1e-9,
            "muted entry returns zero gain"
        )
        Check.close(
            base.gain(forBundleID: "com.apple.Unknown", processID: 777), 1.0, tolerance: 1e-9,
            "unlisted process defaults to unity gain"
        )
    }

    // MARK: - 7. SpectrumRing.snapshot(into:count:after:) & GoniometerRing.snapshot(count:after:)

    Check.suite("Power & Speed — SpectrumRing.snapshot(into:count:after:) states") {
        let ring = SpectrumRing(capacity: 1024)
        let window = 256
        let destination = UnsafeMutablePointer<Float>.allocate(capacity: window)
        defer { destination.deallocate() }

        func pushMono(_ samples: [Float]) {
            samples.withUnsafeBufferPointer { buffer in
                rackSpectrumPush(
                    ring: ring.header,
                    samples: buffer.baseAddress!,
                    frameCount: samples.count,
                    channels: 1
                )
            }
        }

        if case .unavailable = ring.snapshot(into: destination, count: window, after: 1) {
            Check.isTrue(true, "empty ring returns .unavailable")
        } else {
            Check.isTrue(false, "empty ring should return .unavailable")
        }

        pushMono([Float](repeating: -0.0, count: 100))
        if case .unavailable = ring.snapshot(into: destination, count: window, after: 0) {
            Check.isTrue(true, "partially filled ring returns .unavailable")
        } else {
            Check.isTrue(false, "partially filled ring should return .unavailable")
        }

        // Finish filling the 256-sample window entirely with -0.0.
        pushMono([Float](repeating: -0.0, count: 156))
        if case .silent(let written) = ring.snapshot(into: destination, count: window, after: 0) {
            Check.equal(written, 256, "zero samples including -0.0 return .silent(written: 256)")
            Check.equal(
                destination[0].bitPattern, Float(-0.0).bitPattern,
                "-0.0 bitPattern was copied and classified as silent"
            )
        } else {
            Check.isTrue(false, "zero samples including -0.0 should return .silent")
        }

        if case .unchanged = ring.snapshot(into: destination, count: window, after: 256) {
            Check.isTrue(true, "unchanged cursor returns .unchanged")
        } else {
            Check.isTrue(false, "unchanged cursor should return .unchanged")
        }

        var tone = [Float](repeating: 0, count: window)
        for index in tone.indices {
            tone[index] = Float(0.25 * sin(2 * .pi * 1000 * Double(index) / sampleRate))
        }
        pushMono(tone)
        if case .signal(let written) = ring.snapshot(into: destination, count: window, after: 256) {
            Check.equal(written, 512, "non-zero samples return .signal(written: 512)")
        } else {
            Check.isTrue(false, "non-zero samples should return .signal")
        }

        if case .unchanged = ring.snapshot(into: destination, count: window, after: 512) {
            Check.isTrue(true, "repeated query at 512 returns .unchanged")
        } else {
            Check.isTrue(false, "repeated query at 512 should return .unchanged")
        }

        pushMono([Float](repeating: 0, count: window))
        if case .silent(let written) = ring.snapshot(into: destination, count: window, after: 512) {
            Check.equal(written, 768, "returning to silence reports .silent(written: 768)")
        } else {
            Check.isTrue(false, "returning to silence should return .silent")
        }
    }

    Check.suite("Power & Speed — GoniometerRing.snapshot(count:after:) cursor & scratch growth") {
        let ring = GoniometerRing(capacity: 2048)

        func pushFrames(_ range: Range<Int>) {
            let count = range.count
            var interleaved = [Float](repeating: 0, count: count * 2)
            for (offset, frame) in range.enumerated() {
                interleaved[offset * 2] = Float(frame)
                interleaved[offset * 2 + 1] = -Float(frame)
            }
            let storage = UnsafeMutablePointer<Float>.allocate(capacity: interleaved.count)
            defer { storage.deallocate() }
            interleaved.withUnsafeBufferPointer {
                _ = memcpy(storage, $0.baseAddress!, interleaved.count * MemoryLayout<Float>.size)
            }
            let list = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(list.unsafeMutablePointer) }
            list[0] = AudioBuffer(
                mNumberChannels: 2,
                mDataByteSize: UInt32(interleaved.count * MemoryLayout<Float>.size),
                mData: storage
            )
            rackGoniometerPush(
                ring: ring.header,
                buffers: UnsafeMutableAudioBufferListPointer(list.unsafeMutablePointer)
            )
        }

        Check.isTrue(ring.snapshot(count: 256, after: 1) == nil, "empty ring returns nil")

        pushFrames(0..<100)
        Check.isTrue(ring.snapshot(count: 256, after: 0) == nil, "under-filled ring returns nil")

        pushFrames(100..<256)
        if let first = ring.snapshot(count: 256, after: 0) {
            Check.equal(first.written, 256, "filled ring advances cursor to 256")
            Check.equal(first.samples.count, 256, "snapshot returns requested 256 frames")
            Check.equal(first.samples.first, GoniometerSample(left: 0, right: -0.0), "oldest frame matches")
            Check.equal(first.samples.last, GoniometerSample(left: 255, right: -255), "newest frame matches")
        } else {
            Check.isTrue(false, "filled ring should return a snapshot")
        }

        Check.isTrue(ring.snapshot(count: 256, after: 256) == nil, "unchanged cursor returns nil")

        // Exceed initial 512-frame scratch capacity to exercise dynamic scratch growth.
        pushFrames(256..<1280)
        if let grown = ring.snapshot(count: 1024, after: 256) {
            Check.equal(grown.written, 1280, "grown snapshot advances cursor to 1280")
            Check.equal(grown.samples.count, 1024, "grown snapshot returns 1024 frames")
            var allMatch = true
            for offset in 0..<1024 {
                let expected = GoniometerSample(left: Float(256 + offset), right: -Float(256 + offset))
                if grown.samples[offset] != expected {
                    allMatch = false
                    break
                }
            }
            Check.isTrue(allMatch, "every frame in grown 1024-frame snapshot matches")
        } else {
            Check.isTrue(false, "1024-frame snapshot should succeed after pushing 1280 frames")
        }

        Check.isTrue(ring.snapshot(count: 1024, after: 1280) == nil, "unchanged cursor after growth returns nil")
    }

    Check.suite("Power & Speed — TapRenderContext.drainMeters & setCorrelationEnabled") {
        let publisher = ParameterPublisher()
        publisher.publish(.flat, sampleRate: sampleRate)
        let context = makeRenderContext(sampleRate: sampleRate)
        defer { freeRenderContext(context) }
        context.pointee.exchange = publisher.exchange
        context.pointee.slots = publisher.slots

        let tone = makeTone(frequency: 1000, frames: 1024, amplitude: 0.25)

        context.setCorrelationEnabled(false)
        _ = renderInterleaved(context: context, input: tone)
        let disabledMeters = context.drainMeters()
        Check.isTrue(disabledMeters.vuLeft > 0.1 && disabledMeters.vuRight > 0.1, "VU meters still drain when correlation is disabled")
        Check.equal(disabledMeters.correlation, 0, "disabled correlation skips accumulation and returns 0")

        context.setCorrelationEnabled(true)
        _ = renderInterleaved(context: context, input: tone)
        let enabledMeters = context.drainMeters()
        Check.isTrue(enabledMeters.vuLeft > 0.1 && enabledMeters.vuRight > 0.1, "VU meters drain with correlation enabled")
        Check.close(Double(enabledMeters.correlation), 1.0, tolerance: 0.01, "enabled correlation measures in-phase signal")

        let emptyDrain = context.drainMeters()
        Check.equal(emptyDrain.vuLeft, 0, "repeated drainMeters reports 0 VU left")
        Check.equal(emptyDrain.vuRight, 0, "repeated drainMeters reports 0 VU right")
        Check.equal(emptyDrain.correlation, 0, "repeated drainMeters reports 0 correlation")
    }

    // MARK: - 8. Meter silence tail settling (CorrelationMeter, VUMeter, BeatMeter)

    Check.suite("Power & Speed — CorrelationMeter, VUMeter, and BeatMeter silence tail snap to rest") {
        let tick = 0.033

        // CorrelationMeter (both positive and negative excursions).
        var positiveCorr = CorrelationMeter()
        for _ in 0..<30 { positiveCorr.update(rawCorrelation: 1.0, elapsed: tick) }
        Check.isTrue(positiveCorr.value > 0.99, "CorrelationMeter drives off rest positively")
        for _ in 0..<150 { positiveCorr.update(rawCorrelation: 0, elapsed: tick) }
        Check.equal(positiveCorr.value, 0, "CorrelationMeter settles to exact 0 after 150 silence ticks")
        let positiveSettled = positiveCorr
        positiveCorr.update(rawCorrelation: 0, elapsed: tick)
        Check.equal(positiveCorr, positiveSettled, "CorrelationMeter consecutive updates at rest are equal")

        var negativeCorr = CorrelationMeter()
        for _ in 0..<30 { negativeCorr.update(rawCorrelation: -1.0, elapsed: tick) }
        Check.isTrue(negativeCorr.value < -0.99, "CorrelationMeter drives off rest negatively")
        for _ in 0..<150 { negativeCorr.update(rawCorrelation: 0, elapsed: tick) }
        Check.equal(negativeCorr.value, 0, "negative CorrelationMeter settles to exact 0 after 150 silence ticks")
        let negativeSettled = negativeCorr
        negativeCorr.update(rawCorrelation: 0, elapsed: tick)
        Check.equal(negativeCorr, negativeSettled, "negative CorrelationMeter consecutive updates at rest are equal")

        // VUMeter.
        var vu = VUMeter()
        for _ in 0..<30 { vu.update(linearAverage: Float(2 / Double.pi), elapsed: tick) }
        Check.isTrue(vu.position > 0.9, "VUMeter drives off rest on full-scale signal")
        for _ in 0..<150 { vu.update(linearAverage: 0, elapsed: tick) }
        Check.equal(vu.position, 0, "VUMeter position settles to exact 0 after 150 silence ticks")
        Check.isTrue(vu.decibels == -.infinity, "VUMeter decibels settles to -infinity")
        let vuSettled = vu
        vu.update(linearAverage: 0, elapsed: tick)
        Check.equal(vu, vuSettled, "VUMeter consecutive updates at rest are equal")

        // BeatMeter.
        var beat = BeatMeter()
        beat.update(bassDecibels: -6, elapsed: tick)
        Check.isTrue(beat.position > 0.5, "BeatMeter drives off rest on bass onset")
        for _ in 0..<300 { beat.update(bassDecibels: -.infinity, elapsed: tick) }
        Check.equal(beat.position, 0, "BeatMeter position settles to exact 0 after 300 silence ticks")
        let beatSettled = beat
        beat.update(bassDecibels: -.infinity, elapsed: tick)
        Check.equal(beat, beatSettled, "BeatMeter consecutive updates at rest are equal")
    }

    // MARK: - 9. PresetStore async/sync ordering & flush()

    Check.suite("Power & Speed — PresetStore saveAsync, sync ordering, and flush()") {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "rack-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PresetStore(directory: directory)

        var warmParams = DSPParameters.flat
        warmParams.bandGains[3] = 5
        warmParams.isCompressorEnabled = true
        warmParams.stereoWidth = 1.3
        let warm = Preset(
            name: "Warm",
            parameters: warmParams,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let bright = Preset(
            name: "Bright",
            parameters: .flat,
            createdAt: Date(timeIntervalSince1970: 1_700_000_100)
        )

        let rule = AutoSwitchRule(
            condition: .outputDeviceNameContains("Studio"),
            presetID: warm.id
        )

        var mix = AppMix()
        mix.upsert(
            AppMix.Entry(bundleID: "com.apple.Music", processID: 123, displayName: "Music", volume: 0.6)
        )
        let state = PresetStore.SessionState(
            activePresetID: warm.id,
            appMix: mix,
            parameters: warmParams,
            themeID: "silverFace",
            analyzerMode: "spectrum",
            isPoweredOn: true
        )

        store.saveAsync(presets: [warm])
        store.saveAsync(rules: [rule])
        store.saveAsync(state: state)
        store.flush()

        Check.equal(store.loadPresets(), [warm], "loadPresets() matches saveAsync(presets:) after flush()")
        Check.equal(store.loadRules(), [rule], "loadRules() matches saveAsync(rules:) after flush()")
        Check.equal(store.loadState(), state, "loadState() matches saveAsync(state:) after flush()")

        // Queued async writes preserve FIFO order.
        store.saveAsync(presets: [warm])
        store.saveAsync(presets: [warm, bright])
        store.flush()
        Check.equal(store.loadPresets(), [warm, bright], "later saveAsync wins after flush()")

        // Synchronous save following an async save is not overwritten by the earlier async write.
        store.saveAsync(presets: [warm])
        store.save(presets: [bright])
        store.flush()
        Check.equal(store.loadPresets(), [bright], "sync save after saveAsync stays ordered and intact after flush()")
    }
}
