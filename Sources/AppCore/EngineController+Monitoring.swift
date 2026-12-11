import AudioCore
import Foundation
import os

/// The UI work needed by the panels currently on screen.
enum MonitoringMode: Equatable {
    case suspended
    case diagnostics
    case meters(analyzer: AnalyzerMode?, compressor: Bool, limiter: Bool, input: Bool)

    var analyzer: AnalyzerMode? {
        guard case .meters(let analyzer, _, _, _) = self else { return nil }
        return analyzer
    }
}

extension EngineController {
    private static let idleThreshold = Duration.seconds(20)
    private static let heartbeatInterval = Duration.seconds(5)
    private static let silenceThreshold = Duration.milliseconds(500)

    static let log = Logger(subsystem: "dev.rack.Rack", category: "engine")

    // MARK: - Control

    /// Start capturing. The first call on a machine raises the system's
    /// audio-capture permission prompt.
    ///
    /// The settings are handed over *before* the path is built, in the same
    /// actor call, and that ordering is the whole of it. Everything restored
    /// from the last session lives here, on the controller; the actor keeps
    /// its own copy and builds each session from that copy. Nothing used to
    /// carry the parameters or the app mix across, so a freshly started engine
    /// rendered `.flat` while every knob on screen showed the user's saved
    /// sound — Rack looked switched on and did nothing until some control was
    /// moved, which is the one action that had always published. See
    /// `SystemAudioTap.adopt`.
    public func start() {
        errorDetail = nil
        setPoweredOn(true)
        Task { [weak self, tap, captureTask] in
            await captureTask?.value
            guard let self, self.isPoweredOn else { return }
            await tap.adopt(
                parameters: self.parameters, appMix: self.appMix, micMonitor: self.micMonitor
            )
            guard self.isPoweredOn else { return }
            do {
                try await tap.start()
            } catch {
                // The state stream already carries the failure; this catch
                // stops it being an unhandled error.
                _ = error
            }
        }
    }

    public func stop() {
        setPoweredOn(false)
        Task { [tap] in await tap.stop() }
    }

    public func toggle() {
        status.isRunning ? stop() : start()
    }

    // MARK: - Observation

    func observeStateChanges() {
        stateTask = Task { [weak self, tap] in
            // This Task inherits main-actor isolation from `observeStateChanges`,
            // so `apply` needs no hop.
            for await state in tap.stateChanges {
                guard let self else { return }
                self.apply(state)
            }
        }
    }

    private func apply(_ state: SystemAudioTap.State) {
        hardwareRefreshTask?.cancel()
        hardwareRefreshTask = nil

        switch state {
        case .idle:
            status = .idle
        case .starting:
            status = .starting
            startingAt = ContinuousClock.now
            Self.log.notice("engine starting")
        case .running(let info):
            status = .running
            var next = readout
            if let startingAt {
                next.lastStartMilliseconds = (ContinuousClock.now - startingAt).seconds * 1000
                self.startingAt = nil
            }
            next.deviceName = info.outputDeviceName
            next.outputDeviceUID = info.outputDeviceUID
            next.sampleRate = info.sampleRate
            next.outputChannelCount = info.outputChannelCount
            let rateChanged = readout.sampleRate != next.sampleRate
            if next != readout { readout = next }
            if rateChanged { refreshResponseCurve() }

            Self.log.notice(
                """
                engine running — device \(info.outputDeviceName, privacy: .public) \
                (\(info.outputDeviceUID, privacy: .public)) \
                \(info.sampleRate, privacy: .public) Hz \
                → \(info.outputChannelCount, privacy: .public) out \
                — up in \(next.lastStartMilliseconds, privacy: .public) ms
                """
            )
            evaluateAutoSwitch()
            lastHardwareRevision = nil
            if requestedMonitoringMode == .suspended {
                // The device selection and rules still need current hardware
                // information when the display has no polling loop.
                hardwareRefreshTask = Task { [weak self, tap] in
                    let snapshot = await tap.hardwareSnapshot()
                    guard !Task.isCancelled, let self else { return }
                    self.applyHardware(snapshot)
                }
            }
        case .stopped:
            status = .stopped
            Self.log.notice("engine stopped")
        case .failed(let error):
            status = .failed(error.symbolicName ?? error.fourCharCode ?? "\(error.status)")
            errorDetail = error.description
            Self.log.error("engine failed — \(error.description, privacy: .public)")
        }

        if !status.isRunning, status != .starting {
            if isDisplayIdle { isDisplayIdle = false }
            clearMeters()
        }
        updateMonitoring()
    }

    private var requestedMonitoringMode: MonitoringMode {
        guard status.isRunning, isWindowVisible, !isDisplayIdle else { return .suspended }

        let analyzer = enabledPanels.contains(.analyzer) ? analyzerMode : nil
        let compressor = enabledPanels.contains(.compressor)
        let limiter = enabledPanels.contains(.limiter)
        let input = enabledPanels.contains(.input)
        if analyzer != nil || compressor || limiter || input {
            return .meters(analyzer: analyzer, compressor: compressor, limiter: limiter, input: input)
        }
        return enabledPanels.contains(.diagnostics) ? .diagnostics : .suspended
    }

    func updateMonitoring() {
        let nextMode = requestedMonitoringMode
        guard nextMode != monitoringMode else { return }
        monitoringMode = nextMode
        pollTask?.cancel()
        pollTask = nil
        slowPollSleep?.cancel()
        slowPollSleep = nil

        if nextMode == .suspended || nextMode == .diagnostics {
            clearMeters()
        } else if nextMode.analyzer == nil {
            clearAnalyzerMeters()
        }

        if nextMode != .suspended {
            hardwareRefreshTask?.cancel()
            hardwareRefreshTask = nil
        }

        // Order capture changes even when a window is hidden, shown, then
        // hidden again while the first actor call is still outstanding.
        let previousCapture = captureTask
        previousCapture?.cancel()
        let capture = Task { [tap] in
            await previousCapture?.value
            guard !Task.isCancelled else { return }
            let analyzer = nextMode.analyzer
            if nextMode != .suspended { _ = await tap.diagnostics() }
            await tap.setSpectrumEnabled(analyzer?.needsSpectrumCapture == true)
            await tap.setGoniometerEnabled(analyzer?.needsGoniometerCapture == true)
            await tap.setCorrelationEnabled(analyzer != nil)
        }
        captureTask = capture

        guard nextMode != .suspended else { return }
        pollTask = Task { [weak self, tap] in
            await capture.value
            var lastTick = ContinuousClock.now
            var lastChange = lastTick
            var nextHeartbeat = lastTick + Self.heartbeatInterval

            while !Task.isCancelled {
                guard let self else { return }
                if self.isIdleTimeoutEnabled,
                   ContinuousClock.now - self.lastInteractionAt >= Self.idleThreshold {
                    self.forceDisplayIdle()
                    return
                }

                let analyzer = nextMode.analyzer
                let snapshot = await tap.pollSnapshot(
                    includeSpectrum: analyzer?.needsSpectrumCapture == true,
                    spectrumAfter: self.lastSpectrumSequence,
                    includeGoniometer: analyzer?.needsGoniometerCapture == true,
                    goniometerAfter: self.lastGoniometerWritten
                )
                guard !Task.isCancelled else { return }

                let now = ContinuousClock.now
                let elapsed = (now - lastTick).seconds
                lastTick = now
                if self.applyMeters(snapshot, mode: nextMode, now: now, elapsed: elapsed) {
                    lastChange = now
                }

                let heartbeat = now >= nextHeartbeat
                if heartbeat {
                    nextHeartbeat = now + Self.heartbeatInterval
                    self.applyCounters(snapshot.diagnostics)
                    Self.logHeartbeat(snapshot.diagnostics)
                }
                await self.refreshLists(for: snapshot, heartbeat: heartbeat)
                guard !Task.isCancelled else { return }

                if nextMode == .diagnostics {
                    try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200))
                } else if now - max(lastChange, self.lastInteractionAt) >= Self.silenceThreshold {
                    // Allow an interaction to interrupt the silent cadence.
                    let sleep = Task {
                        _ = try? await Task.sleep(for: .milliseconds(200), tolerance: .milliseconds(30))
                    }
                    self.slowPollSleep = sleep
                    await sleep.value
                    guard !Task.isCancelled else { return }
                    self.slowPollSleep = nil
                } else {
                    try? await Task.sleep(for: .milliseconds(33), tolerance: .milliseconds(6))
                }
            }
        }
    }

    func applyAnalyzerMode() {
        if analyzerMode != .spectrum, analyzerMode != .overlay {
            advance(\.spectrumBallistics) { $0.reset() }
        }
        if analyzerMode != .pulse { advance(\.beatMeter) { $0.reset() } }
        if !analyzerMode.needsSpectrumCapture {
            lastSpectrumSequence = 0
            lastSpectrumTick = nil
        }
        if !analyzerMode.needsGoniometerCapture { clearGoniometer() }
        updateMonitoring()
    }

    private func clearAnalyzerMeters() {
        advance(\.meterLeft) { $0.reset() }
        advance(\.meterRight) { $0.reset() }
        advance(\.vuLeft) { $0.reset() }
        advance(\.vuRight) { $0.reset() }
        advance(\.correlation) { $0.reset() }
        advance(\.spectrumBallistics) { $0.reset() }
        advance(\.beatMeter) { $0.reset() }
        lastSpectrumSequence = 0
        lastSpectrumTick = nil
        clearGoniometer()
    }

    private func clearGoniometer() {
        if !goniometerSamples.isEmpty { goniometerSamples = [] }
    }

    private func clearMeters() {
        clearAnalyzerMeters()
        advance(\.compressorReductionDecibels) { $0 = 0 }
        advance(\.limiterReductionDecibels) { $0 = 0 }
        advance(\.feedbackDuckDecibels) { $0 = 0 }
    }

    func exitDisplayIdle() {
        guard isDisplayIdle else { return }
        isDisplayIdle = false
        lastInteractionAt = ContinuousClock.now
        updateMonitoring()
    }

    public func forceDisplayIdle() {
        guard status.isRunning, !isDisplayIdle else { return }
        isDisplayIdle = true
        updateMonitoring()
    }

    public func toggleDisplayIdle() {
        if isDisplayIdle {
            exitDisplayIdle()
        } else {
            forceDisplayIdle()
        }
    }

    private func applyMeters(
        _ snapshot: SystemAudioTap.PollSnapshot,
        mode: MonitoringMode,
        now: ContinuousClock.Instant,
        elapsed: Double
    ) -> Bool {
        let newSession = snapshot.sessionGeneration != lastSessionGeneration
        if newSession {
            lastSessionGeneration = snapshot.sessionGeneration
            lastSpectrumSequence = 0
            lastSpectrumTick = nil
            lastGoniometerWritten = 0
        }
        guard case .meters(let analyzer, let compressor, let limiter, let input) = mode else {
            return false
        }

        let diagnostics = snapshot.diagnostics
        var changed = newSession
        if analyzer != nil {
            changed = advance(\.meterLeft) {
                $0.update(linearPeak: diagnostics.peakLeft, elapsed: elapsed)
            } || changed
            changed = advance(\.meterRight) {
                $0.update(linearPeak: diagnostics.peakRight, elapsed: elapsed)
            } || changed
            changed = advance(\.correlation) {
                $0.update(rawCorrelation: diagnostics.correlation, elapsed: elapsed)
            } || changed
            changed = advance(\.vuLeft) {
                $0.update(linearAverage: diagnostics.vuLeft, elapsed: elapsed)
            } || changed
            changed = advance(\.vuRight) {
                $0.update(linearAverage: diagnostics.vuRight, elapsed: elapsed)
            } || changed
        }
        if compressor {
            changed = advance(\.compressorReductionDecibels) {
                $0 = Self.displayReduction(diagnostics.compressorReductionDecibels)
            } || changed
        }
        if limiter {
            changed = advance(\.limiterReductionDecibels) {
                $0 = Self.displayReduction(diagnostics.limiterReductionDecibels)
            } || changed
        }
        if input {
            changed = advance(\.feedbackDuckDecibels) {
                $0 = Self.displayReduction(diagnostics.feedbackDuckDecibels)
            } || changed
        }
        if let frame = snapshot.spectrumFrame {
            let elapsed = lastSpectrumTick.map { (now - $0).seconds } ?? elapsed
            lastSpectrumTick = now
            lastSpectrumSequence = frame.sequence
            let frameElapsed = min(max(elapsed, 0), 1)
            switch analyzer {
            case .spectrum, .overlay:
                changed = advance(\.spectrumBallistics) {
                    $0.update(bandsDecibels: frame.bandsDecibels, elapsed: frameElapsed)
                } || changed
            case .pulse:
                let bass = BeatMeter.bassLevel(
                    bandsDecibels: frame.bandsDecibels,
                    bandFrequencies: Self.bandFrequencies(count: frame.bandsDecibels.count)
                )
                changed = advance(\.beatMeter) {
                    $0.update(bassDecibels: bass, elapsed: frameElapsed)
                } || changed
            default:
                break
            }
        }
        if let samples = snapshot.goniometerSamples {
            lastGoniometerWritten = snapshot.goniometerWritten
            if samples != goniometerSamples {
                goniometerSamples = samples
                changed = true
            }
        }

        return changed || diagnostics.peakLeft != 0 || diagnostics.peakRight != 0
            || diagnostics.compressorReductionDecibels != 0
            || diagnostics.limiterReductionDecibels != 0
            || diagnostics.feedbackDuckDecibels != 0
            || !analyzerIsAtRest(in: analyzer)
    }

    private func analyzerIsAtRest(in mode: AnalyzerMode?) -> Bool {
        guard let mode else { return true }
        guard meterLeft.holdDecibels == -.infinity, meterRight.holdDecibels == -.infinity,
              correlation.value == 0
        else { return false }

        switch mode {
        case .spectrum, .overlay:
            return spectrumBallistics.isAtRest
        case .pulse:
            return beatMeter.position == 0
        case .goniometer, .oscilloscope:
            return goniometerSamples.allSatisfy { $0.left == 0 && $0.right == 0 }
        case .vu, .response, .off:
            return true
        }
    }

    private static func displayReduction(_ decibels: Float) -> Float {
        decibels < 0.01 ? 0 : decibels
    }

    /// The band centres for a frame of `count` bands.
    ///
    /// The same geometric series `SpectrumAnalyzer.bandFrequencies` is built
    /// from, restated here from the public `FrequencyResponse` API —
    /// `SpectrumAnalyzer` itself is AudioCore-internal, the FFT machinery's
    /// own concern, not a type this layer is meant to name.
    ///
    /// Memoised on the count, because the analyzer publishes thirty frames a
    /// second and every one of them has the same band count as the last. Built
    /// fresh each time, this was 31 `pow` calls and an array allocation thirty
    /// times a second to produce a constant. The cache is one entry deep: the
    /// count only ever changes if the analyzer is reconfigured, which nothing
    /// currently does at runtime.
    private static var cachedBandFrequencies: (count: Int, values: [Double]) = (0, [])

    private static func bandFrequencies(count: Int) -> [Double] {
        if cachedBandFrequencies.count == count { return cachedBandFrequencies.values }
        let values = FrequencyResponse.logSpacedFrequencies(count: count)
        cachedBandFrequencies = (count, values)
        return values
    }

    /// Populate an applications-only layout when it is shown, without a timer.
    func refreshApplicationsIfMonitoringIsSuspended() async {
        guard status.isRunning, isWindowVisible, requestedMonitoringMode == .suspended else {
            return
        }
        let processes = await tap.processesSnapshot()
        guard !Task.isCancelled, requestedMonitoringMode == .suspended else { return }
        if audioProcesses != processes { audioProcesses = processes }
    }

    private func refreshLists(for snapshot: SystemAudioTap.PollSnapshot, heartbeat: Bool) async {
        if snapshot.hardwareRevision != lastHardwareRevision {
            let hardware = await tap.hardwareSnapshot()
            guard !Task.isCancelled else { return }
            lastHardwareRevision = snapshot.hardwareRevision
            applyHardware(hardware)
        }
        if snapshot.processRevision != lastProcessRevision
            || (heartbeat && enabledPanels.contains(.applications))
        {
            let processes = await tap.processesSnapshot()
            guard !Task.isCancelled else { return }
            lastProcessRevision = snapshot.processRevision
            if audioProcesses != processes { audioProcesses = processes }
        }
    }

    private func applyHardware(_ snapshot: DeviceSnapshot) {
        hasHardwareSnapshot = true
        if outputDevices != snapshot.outputDevices { outputDevices = snapshot.outputDevices }
        if inputDevices != snapshot.inputDevices { inputDevices = snapshot.inputDevices }
        if controlledApplicationIDs != snapshot.controlledApplicationIDs {
            controlledApplicationIDs = snapshot.controlledApplicationIDs
        }
        if isMicHeldForFeedback != snapshot.isMicHeldForFeedback {
            isMicHeldForFeedback = snapshot.isMicHeldForFeedback
        }
    }

    private func applyCounters(_ diagnostics: SystemAudioTap.Diagnostics) {
        let next = EngineCounters(
            framesRendered: diagnostics.framesRendered,
            buffersRendered: diagnostics.buffersRendered,
            silentBuffers: diagnostics.silentBuffers,
            mismatchedBuffers: diagnostics.mismatchedBuffers,
            inputChannelCount: diagnostics.inputChannelCount,
            dspFaults: diagnostics.dspFaults,
            publicationCount: diagnostics.publicationCount
        )
        if next != counters { counters = next }
    }

    private static func logHeartbeat(_ diagnostics: SystemAudioTap.Diagnostics) {
        log.info(
            """
            frames=\(diagnostics.framesRendered, privacy: .public) \
            ioprocs=\(diagnostics.buffersRendered, privacy: .public) \
            silent=\(diagnostics.silentBuffers, privacy: .public) \
            mismatched=\(diagnostics.mismatchedBuffers, privacy: .public) \
            in=\(diagnostics.inputChannelCount, privacy: .public)ch \
            peakL=\(diagnostics.peakLeft, privacy: .public) \
            peakR=\(diagnostics.peakRight, privacy: .public)
            """
        )
    }

    /// Avoids Observation's in-place mutation accessor for unchanged meters.
    @discardableResult
    private func advance<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<EngineController, Value>,
        _ step: (inout Value) -> Void
    ) -> Bool {
        let current = self[keyPath: keyPath]
        var next = current
        step(&next)
        guard next != current else { return false }
        self[keyPath: keyPath] = next
        return true
    }
}
