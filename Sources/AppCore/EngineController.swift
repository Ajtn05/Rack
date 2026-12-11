import AppKit
import AudioCore
import DesignSystem
import Foundation
import Observation
import os

/// What the engine is doing, in terms a screen can render.
///
/// Deliberately not `SystemAudioTap.State`. Translating here is what lets the
/// App target stay free of any audio import, and it means a Core Audio type
/// changing shape does not ripple into the UI.
public enum EngineStatus: Equatable, Sendable {
    case idle
    case starting
    case running
    case stopped
    case failed(String)

    public var isRunning: Bool { self == .running }

    /// The one string any panel shows for this state.
    ///
    /// One case, one word, everywhere. Three panels previously described the
    /// same stopped engine as `Idle`, `ENGINE OFF` and `IDLE`, each having
    /// invented its own wording and its own casing at the point of use — which
    /// reads as three different conditions rather than one.
    ///
    /// `.idle` and `.stopped` deliberately share a word. The distinction
    /// between "has not run yet" and "has run and been stopped" is real inside
    /// the engine and means nothing to someone looking at the front of it: in
    /// both cases the power is off.
    ///
    /// Cased here rather than by the caller, so nobody has to remember to
    /// `.uppercased()` it and nobody can forget.
    public var displayName: String {
        switch self {
        case .idle, .stopped: "OFF"
        case .starting: "STARTING"
        case .running: "RUNNING"
        case .failed: "FAULT"
        }
    }
}

/// Device and session information shared by the rack and menu bar.
public struct EngineReadout: Equatable, Sendable {
    public var deviceName: String = "—"
    public var outputDeviceUID: String?
    public var sampleRate: Double = 0
    public var outputChannelCount: Int = 0
    public var lastStartMilliseconds: Double = 0
}

/// IOProc and publication counters refreshed on the diagnostics heartbeat.
public struct EngineCounters: Equatable, Sendable {
    public var framesRendered: UInt64 = 0
    public var buffersRendered: UInt64 = 0
    public var silentBuffers: UInt64 = 0
    public var mismatchedBuffers: UInt64 = 0
    public var inputChannelCount: Int = 0
    public var dspFaults: UInt64 = 0
    public var publicationCount: UInt64 = 0

    public var averageBufferFrames: UInt64 {
        guard buffersRendered > 0 else { return 0 }
        return framesRendered / buffersRendered
    }
}

/// Owns the audio engine and exposes it to the UI.
@MainActor
@Observable
@dynamicMemberLookup
public final class EngineController {
    public internal(set) var status: EngineStatus = .idle
    public internal(set) var readout = EngineReadout()

    public internal(set) var counters = EngineCounters()
    public internal(set) var compressorReductionDecibels: Float = 0
    public internal(set) var limiterReductionDecibels: Float = 0
    public internal(set) var feedbackDuckDecibels: Float = 0 {
        didSet {
            let ducking = feedbackDuckDecibels > 0.1
            if ducking != isDuckingFeedback { isDuckingFeedback = ducking }
        }
    }

    public internal(set) var meterLeft = PeakMeter()
    public internal(set) var meterRight = PeakMeter()

    /// VU ballistics, alongside the peak ones — a different filter over a
    /// different signal (mean rectified magnitude, not peak), for the VU
    /// display mode. Kept live regardless of `analyzerMode`, the same way
    /// `meterLeft`/`meterRight` are: the audio thread's extra accumulation
    /// work is one add per sample, already paid for measuring peaks.
    public internal(set) var vuLeft = VUMeter()
    public internal(set) var vuRight = VUMeter()

    /// Phase correlation ballistics, same "always live" reasoning as
    /// `vuLeft`/`vuRight` — it sits in the analyzer's persistent meter
    /// strip, visible regardless of `analyzerMode`, not behind a mode of its
    /// own.
    public internal(set) var correlation = CorrelationMeter()

    /// True after `idleThreshold` has passed with no control touched — a
    /// knob turned, a preset recalled, a mode switched. Old VFD and LCD
    /// displays on hi-fi gear go to standby on exactly this signal: not
    /// because the music stopped, but because nobody has operated the unit
    /// for a while.
    ///
    /// When it trips, monitoring stops outright rather than merely slowing:
    /// `enterDisplayIdle` cancels the poll loop and takes the analyzer's
    /// capture out of the IOProc, and the panels swap their live meters for a
    /// standby placeholder. The audio itself keeps flowing — only the looking
    /// at it stops — and the next interaction wakes it (`exitDisplayIdle`). A
    /// stopped poll is the point: a display nobody is watching should cost
    /// nothing to run, not a sixth of its active cost.
    public internal(set) var isDisplayIdle = false

    /// Whether the Rack window can currently display the meters.
    public private(set) var isWindowVisible = false

    public func setWindowVisible(_ visible: Bool) {
        guard visible != isWindowVisible else { return }
        isWindowVisible = visible
        if visible { lastInteractionAt = ContinuousClock.now }
        updateMonitoring()
    }

    /// Whether the monitor is allowed to dim itself at all. Off for someone
    /// who wants the display readable across the room, or who finds a
    /// meter that changes brightness on its own more distracting than the
    /// battery saving is worth.
    public var isIdleTimeoutEnabled = true {
        didSet {
            guard isIdleTimeoutEnabled != oldValue else { return }
            // Turning the timeout off has to actively wake a display that has
            // already slept — restart the poll loop and re-arm capture — not
            // merely clear the flag, since idle now means the loop is gone.
            if !isIdleTimeoutEnabled { exitDisplayIdle() }
            noteInteraction()
        }
    }

    /// The most recent interaction or occasion when the Rack became visible.
    @ObservationIgnored var lastInteractionAt = ContinuousClock.now

    /// The full decoded Core Audio error, kept separately from `status` so a
    /// screen can show the one-line summary and the detail independently.
    public internal(set) var errorDetail: String?

    /// Whether the user wants the amplifier on, as opposed to whether it
    /// currently *is* — `status` answers the second question and is the wrong
    /// one to persist, since it also carries "starting" and "failed", neither
    /// of which is an instruction.
    ///
    /// Restored at launch and acted on there. Rack processes every sound the
    /// Mac makes, registers a login item and can live in the menu bar with no
    /// window at all, and none of that means anything if opening it leaves the
    /// engine switched off waiting to be found — which is what it did, because
    /// nothing but the Power control ever called `start()`.
    ///
    /// A saved *off* is still honoured: someone who switched the amplifier off
    /// and quit meant it, and coming back up playing would be the opposite
    /// mistake. Absent from the file — every state written before this existed
    /// — means on.
    @ObservationIgnored var isPoweredOn = true

    func setPoweredOn(_ powered: Bool) {
        guard isPoweredOn != powered else { return }
        isPoweredOn = powered
        noteInteraction()
    }

    /// The current DSP settings. Mutate through `update`, which republishes.
    public private(set) var parameters: DSPParameters = .flat

    /// The combined response of the chain, in the form a curve draws.
    ///
    /// Cached rather than computed when asked for. A SwiftUI body re-evaluates
    /// whenever anything it reads changes, and the meters change sixty times a
    /// second — so a computed property here would sweep twelve filters across
    /// a hundred and twenty points sixty times a second to produce the same
    /// answer. It only changes when the parameters or the sample rate do, and
    /// it is recomputed exactly there.
    public internal(set) var responseCurve: [ResponseCurve.Point] = []

    /// What the equalizer's display is showing.
    ///
    /// `.off` is not cosmetic — it takes the capture out of the IOProc and
    /// stops the analysis thread entirely.
    public var analyzerMode: AnalyzerMode = .spectrum {
        didSet {
            guard analyzerMode != oldValue else { return }
            applyAnalyzerMode()
            noteInteraction()
        }
    }

    /// Bar heights and peak markers, with their ballistics.
    public internal(set) var spectrumBallistics = SpectrumBallistics()

    /// The Pulse mode's needle ballistics — reads the same bands
    /// `spectrumBallistics` does, reduced to a bass-onset gauge. See
    /// `BeatMeter`.
    public internal(set) var beatMeter = BeatMeter()

    /// The last frame taken from the analyzer, and when. Asking for anything
    /// newer than this is how sixty polls a second turn into thirty updates.
    @ObservationIgnored var lastSpectrumSequence: UInt64 = 0
    @ObservationIgnored var lastGoniometerWritten: UInt64 = 0
    @ObservationIgnored var lastSessionGeneration: UInt64 = 0
    @ObservationIgnored var lastSpectrumTick: ContinuousClock.Instant?

    /// The goniometer's raw material: the most recent window of stereo
    /// pairs, undecorated. Unlike `spectrumBallistics` this carries no
    /// ballistic state of its own — each poll's window fully replaces the
    /// last one rather than decaying into it, which is enough to show a
    /// stereo image's *shape* at display rate without a phosphor-persistence
    /// model this first pass does not attempt.
    public internal(set) var goniometerSamples: [GoniometerSample] = []

    /// Per-application volume and mute. Mutate through the helpers in
    /// `AppMixController`.
    public internal(set) var appMix = AppMix()

    // MARK: - Library

    public internal(set) var presets: [Preset] = []
    public internal(set) var rules: [AutoSwitchRule] = []
    public internal(set) var activePresetID: UUID?

    /// The frontmost application's bundle ID, for rules that switch on it.
    public internal(set) var foregroundAppBundleID: String?

    /// The selected skin. Changing it redraws everything and touches no other
    /// state — which is the entire claim the DesignSystem boundary makes.
    public var themeID: String = ThemeRegistry.fallback.id {
        didSet {
            guard themeID != oldValue else { return }
            theme = ThemeRegistry.theme(id: themeID)
            noteInteraction()
        }
    }

    public private(set) var theme: any Theme = ThemeRegistry.fallback

    /// Which panel sits where. User-arranged by dragging a panel's own title
    /// bar onto another — see `RackScreen` — and otherwise the rack's own
    /// order.
    public var panelOrder: [RackPanelKind] = RackPanelKind.defaultOrder {
        didSet { noteInteraction() }
    }

    /// Visibility is a layout preference; hiding a panel never bypasses its DSP.
    /// Writes go through `setPanelEnabled` so the amplifier cannot be removed.
    public private(set) var enabledPanels = RackPanelKind.defaultEnabledPanels {
        didSet {
            guard enabledPanels != oldValue else { return }
            noteInteraction()
            updateMonitoring()
        }
    }

    public var visiblePanelOrder: [RackPanelKind] {
        panelOrder.filter { enabledPanels.contains($0) }
    }

    public func setPanelEnabled(_ kind: RackPanelKind, isEnabled: Bool) {
        guard kind != .amplifier, enabledPanels.contains(kind) != isEnabled else { return }
        if isEnabled {
            enabledPanels.insert(kind)
        } else {
            enabledPanels.remove(kind)
        }
    }

    public func resetPanelVisibility() {
        guard enabledPanels != RackPanelKind.defaultEnabledPanels else { return }
        enabledPanels = RackPanelKind.defaultEnabledPanels
    }

    /// Moves `kind` so it sits immediately before `destination`, for a panel
    /// dropped onto another one. A no-op for a panel dropped onto itself, or
    /// naming a kind that is not (or is no longer) in `panelOrder` — both
    /// silent rather than a crash, since a drag session can easily outlive
    /// the state it started with.
    public func movePanel(_ kind: RackPanelKind, before destination: RackPanelKind) {
        guard kind != destination, let sourceIndex = panelOrder.firstIndex(of: kind) else { return }
        panelOrder.remove(at: sourceIndex)
        let destinationIndex = panelOrder.firstIndex(of: destination) ?? panelOrder.count
        panelOrder.insert(kind, at: destinationIndex)
    }

    /// Which panels currently take a full row rather than tiling beside
    /// whatever else fits — `RackPanelKind.defaultIsFullWidth` until the user
    /// touches a panel's own width toggle, and whatever they left it at after
    /// that.
    ///
    /// Automatic width-based tiling already keeps a panel from being asked to
    /// shrink past what its own content needs; what it cannot know is that
    /// two panels which both fit side by side may still be a bad pairing —
    /// a short one beside a tall one wastes exactly as much height as it
    /// saves in width. That judgement is the user's, which is what this
    /// toggle is for.
    public var fullWidthPanels: Set<RackPanelKind> = Set(RackPanelKind.allCases.filter(\.defaultIsFullWidth)) {
        didSet { noteInteraction() }
    }

    /// Flips one panel's own width preference.
    public func toggleFullWidth(_ kind: RackPanelKind) {
        if fullWidthPanels.contains(kind) {
            fullWidthPanels.remove(kind)
        } else {
            fullWidthPanels.insert(kind)
        }
    }

    /// Which panels stretch to match the tallest panel in their own row
    /// rather than stopping at their own content's height. Empty by default
    /// — matching height changes nothing about which panels tile together,
    /// only how a shorter one looks once it is beside a taller one, so there
    /// is no equivalent to `defaultIsFullWidth` here worth defaulting to.
    public var fullHeightPanels: Set<RackPanelKind> = [] {
        didSet { noteInteraction() }
    }

    /// Flips one panel's own height preference.
    public func toggleFullHeight(_ kind: RackPanelKind) {
        if fullHeightPanels.contains(kind) {
            fullHeightPanels.remove(kind)
        } else {
            fullHeightPanels.insert(kind)
        }
    }

    /// Decoded leniently, the same way `themeID` and `analyzerMode` are: a
    /// saved name nothing recognises any more is dropped rather than failing
    /// the whole file, and a kind the save predates — added in a later
    /// version — is appended rather than never appearing at all.
    private static func restoredPanelOrder(from saved: [String]?) -> [RackPanelKind] {
        guard let saved else { return RackPanelKind.defaultOrder }
        let known = saved.compactMap(RackPanelKind.init(rawValue:))
        let missing = RackPanelKind.allCases.filter { !known.contains($0) }
        return known + missing
    }

    let store: PresetStore

    @ObservationIgnored private let foregroundMonitor = ForegroundAppMonitor()
    @ObservationIgnored private nonisolated(unsafe) var stateSaveTask: Task<Void, Never>?

    /// Where the library lives, for a "show me the files" affordance.
    public var libraryPath: String { store.directoryPath }

    /// Record a user/system interaction: reset the idle clock, wake the
    /// display if it was asleep, and persist.
    ///
    /// Kept apart from `scheduleStateSave()` so the two can vary
    /// independently: a future caller that only needs to persist (a
    /// migration, a restore) can call `scheduleStateSave()` without silently
    /// cancelling standby, and a future interaction that has nothing to
    /// persist yet still wakes the display.
    func noteInteraction() {
        lastInteractionAt = ContinuousClock.now
        slowPollSleep?.cancel()
        if isDisplayIdle { exitDisplayIdle() }
        scheduleStateSave()
    }

    /// Coalesce slider changes before sending a session snapshot to the store.
    func scheduleStateSave() {
        stateSaveTask?.cancel()
        stateSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.stateSaveTask = nil
            self.enqueueStateSave()
        }
    }

    /// Commit a pending debounced save and drain the store before termination.
    public func flushPendingSaves() {
        if let stateSaveTask {
            stateSaveTask.cancel()
            self.stateSaveTask = nil
            enqueueStateSave()
        }
        store.flush()
    }

    private func enqueueStateSave() {
        store.saveAsync(
            state: PresetStore.SessionState(
                activePresetID: activePresetID,
                appMix: appMix,
                parameters: parameters,
                themeID: themeID,
                analyzerMode: analyzerMode.rawValue,
                isIdleTimeoutEnabled: isIdleTimeoutEnabled,
                panelOrder: panelOrder.map(\.rawValue),
                enabledPanels: enabledPanels.map(\.rawValue),
                fullWidthPanels: fullWidthPanels.map(\.rawValue),
                fullHeightPanels: fullHeightPanels.map(\.rawValue),
                isMenuBarOnly: isMenuBarOnly,
                micMonitor: micMonitor,
                isPoweredOn: isPoweredOn
            )
        )
    }

    /// The processes Core Audio can route audio for, refreshed while running.
    public internal(set) var audioProcesses: [AudioProcessInfo] = []

    /// Which applications actually have an individual tap.
    public internal(set) var controlledApplicationIDs: Set<String> = []

    /// Everywhere audio could be sent, refreshed when hardware changes.
    public internal(set) var outputDevices: [OutputDeviceInfo] = []

    /// Everywhere audio could be captured from, for the mic monitor's picker.
    /// Refreshed alongside `outputDevices` when hardware changes.
    public internal(set) var inputDevices: [InputDeviceInfo] = []

    // MARK: - Microphone monitoring

    /// Live mic monitoring settings. Mutate through the properties below,
    /// each of which pushes to the engine — switching the monitor on or
    /// changing device costs a rebuild, level and mute do not.
    public internal(set) var micMonitor = MicMonitor()

    private func applyMicMonitor(_ transform: (inout MicMonitor) -> Void) {
        var next = micMonitor
        transform(&next)
        guard next != micMonitor else { return }
        let refreshFeedbackHold = next.isEnabled != micMonitor.isEnabled
            || next.isFeedbackGuardEnabled != micMonitor.isFeedbackGuardEnabled
        micMonitor = next
        Task { [weak self, tap] in
            await tap.setMicMonitor(next)
            guard refreshFeedbackHold else { return }
            let held = await tap.isMicHeldForFeedback()
            guard let self, self.micMonitor.isEnabled == next.isEnabled,
                  self.micMonitor.isFeedbackGuardEnabled == next.isFeedbackGuardEnabled
            else { return }
            if self.isMicHeldForFeedback != held { self.isMicHeldForFeedback = held }
        }
        noteInteraction()
    }

    /// Whether the microphone is in the signal path.
    ///
    /// Off by default and never turned on by anything but this — see
    /// `MicMonitor` for why a monitoring feature that can howl should not
    /// start itself.
    public var isMicMonitorEnabled: Bool {
        get { micMonitor.isEnabled }
        set { applyMicMonitor { $0.isEnabled = newValue } }
    }

    public var micMonitorVolume: Double {
        get { micMonitor.volume }
        set { applyMicMonitor { $0.volume = newValue } }
    }

    public var isMicMonitorMuted: Bool {
        get { micMonitor.isMuted }
        set { applyMicMonitor { $0.isMuted = newValue } }
    }

    /// The selected input's UID, or nil for the system default.
    public var micMonitorDeviceUID: String? {
        micMonitor.deviceUID
    }

    public func selectMicMonitorDevice(uid: String) {
        applyMicMonitor { $0.deviceUID = uid }
    }

    /// The level knob's readout, as a percentage — the same convention the
    /// reverb and echo mix knobs use.
    public var micMonitorVolumeDisplay: String {
        "\(Int((micMonitor.volume * 100).rounded()))"
    }

    /// What the picker shows as selected. Falls back to whichever device the
    /// system currently calls the default, so the row is never blank — a
    /// monitor with no visible selection reads as broken, when in fact "no
    /// explicit choice" is a perfectly ordinary state.
    public var micMonitorSelection: Set<String> {
        if let uid = micMonitor.deviceUID { return [uid] }
        return inputDevices.first.map { [$0.uid] } ?? []
    }

    /// Whether the feedback guard is holding the microphone out of the signal
    /// path because the output is a loudspeaker.
    ///
    /// Refreshed when the hardware, monitor switch, or guard setting changes.
    public internal(set) var isMicHeldForFeedback = false

    /// Whether to hold the monitor closed when the output is a loudspeaker.
    ///
    /// See `MicMonitor.isFeedbackGuardEnabled` for why this is defeatable at
    /// all.
    public var isFeedbackGuardEnabled: Bool {
        get { micMonitor.isFeedbackGuardEnabled }
        set { applyMicMonitor { $0.isFeedbackGuardEnabled = newValue } }
    }

    /// True while the howl detector is actually cutting the microphone, for a
    /// lamp that says so — the same convention `isLimiting` uses.
    public private(set) var isDuckingFeedback = false

    /// What the detector is taking off, for the readout. Always a cut, so it
    /// reads as one.
    public var feedbackDuckDisplay: String {
        "−\(feedbackDuckDecibels.formatted(.number.precision(.fractionLength(1))))"
    }

    /// Whether the monitor is switched on but has nothing to capture from —
    /// the saved interface is unplugged, or the Mac has no input at all.
    /// Worth saying out loud rather than leaving as silence the user has to
    /// diagnose.
    public var isMicMonitorDeviceMissing: Bool {
        guard micMonitor.isEnabled else { return false }
        if inputDevices.isEmpty { return true }
        guard let uid = micMonitor.deviceUID else { return false }
        return !inputDevices.contains { $0.uid == uid }
    }

    /// Send system audio somewhere else.
    ///
    /// Changes the system default, so every other application follows too —
    /// which is what a source selector on an amplifier does. The engine's own
    /// device listener then rebuilds the capture path onto it.
    ///
    /// The UID goes straight to the tap rather than being resolved against
    /// `outputDevices` here first — that cache is up to several seconds old,
    /// and resolving against it risked handing the tap an object ID for a
    /// device that had since reconnected under a new one. `selectOutputDevice`
    /// re-resolves live; a failure there is logged rather than swallowed,
    /// because a selection that silently does nothing is indistinguishable
    /// from a switch that does not work.
    public func selectOutputDevice(uid: String) {
        Task { [tap] in
            do {
                try await tap.selectOutputDevice(uid: uid)
            } catch {
                Self.log.error(
                    "output device selection failed — \(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    /// Push per-application settings to the engine.
    ///
    /// Adding or removing an application rebuilds the aggregate device and so
    /// costs a brief gap; changing a volume does not.
    func applyAppMix(_ mix: AppMix) {
        appMix = mix
        Task { [tap, mix] in await tap.setAppMix(mix) }
        noteInteraction()
    }

    // MARK: - Parameters

    /// Change settings and push them to the audio thread.
    ///
    /// Safe to call on every frame of a slider drag: publication is a compile
    /// plus two atomics, and the audio thread takes the most recent block and
    /// skips any it missed.
    public func update(_ transform: (inout DSPParameters) -> Void) {
        var next = parameters
        transform(&next)
        let normalised = next.normalised()
        let previous = parameters
        guard normalised != previous else { return }

        parameters = normalised
        if normalised.preampDecibels != previous.preampDecibels
            || normalised.bandGains != previous.bandGains
            || normalised.toneBassDecibels != previous.toneBassDecibels
            || normalised.toneTrebleDecibels != previous.toneTrebleDecibels
            || normalised.isToneDefeated != previous.isToneDefeated
            || normalised.boostDepthDecibels != previous.boostDepthDecibels
            || normalised.isHeadroomCompensationEnabled != previous.isHeadroomCompensationEnabled
            || (normalised.boostDepthDecibels > 0 && normalised.volume != previous.volume)
        {
            refreshResponseCurve()
        }
        Task { [tap] in await tap.setParameters(normalised) }
        noteInteraction()
    }

    /// Every individually-settable `DSPParameters` property
    /// (`engine.compressorRatio`, `engine.reverbWetAmount`, …) resolves
    /// through here rather than through 30 hand-written
    /// `get { parameters.x } set { update { $0.x = newValue } } }` pairs —
    /// the mutation semantics (normalise, recompute the response curve,
    /// publish to the audio thread, schedule a save) live once, in
    /// `update(_:)`, not once per property.
    public subscript<V>(dynamicMember keyPath: WritableKeyPath<DSPParameters, V>) -> V {
        get { parameters[keyPath: keyPath] }
        set { update { $0[keyPath: keyPath] = newValue } }
    }

    public func setBandGain(_ decibels: Double, forBand index: Int) {
        update { parameters in
            guard parameters.bandGains.indices.contains(index) else { return }
            parameters.bandGains[index] = decibels
        }
    }

    public func bandGain(forBand index: Int) -> Double {
        parameters.bandGains.indices.contains(index) ? parameters.bandGains[index] : 0
    }

    /// Boost depth for the readout beside its knob.
    public var boostDepthDisplay: String {
        parameters.boostDepthDecibels.formatted(.number.precision(.fractionLength(1)))
    }

    private func toneDisplay(_ value: Double) -> String {
        let text = value.formatted(.number.precision(.fractionLength(1)))
        return value > 0 ? "+\(text)" : text
    }

    public var toneBassDisplay: String { toneDisplay(parameters.toneBassDecibels) }
    public var toneTrebleDisplay: String { toneDisplay(parameters.toneTrebleDecibels) }

    /// What headroom compensation is currently cutting, cached alongside the
    /// response curve for the same reason: it takes a `FrequencyResponse` —
    /// `pow`, `sin` and `cos` — to compute, and a view re-evaluates far more
    /// often than the parameters or the sample rate actually change.
    public internal(set) var headroomCompensationDecibels: Double = 0

    /// The amount being subtracted, for the readout — so the behaviour is
    /// never a mystery. Signed, because it is always a cut.
    public var headroomCompensationDisplay: String {
        (-headroomCompensationDecibels).formatted(.number.precision(.fractionLength(1)))
    }

    // MARK: - Limiter

    /// What the limiter is currently taking off, for the readout. Always a
    /// cut, so it reads as one — the same convention
    /// `compressorGainReductionDisplay` uses.
    public var limiterReductionDisplay: String {
        "−\(limiterReductionDecibels.formatted(.number.precision(.fractionLength(1))))"
    }

    /// True while the limiter is actually holding the signal back, for a lamp
    /// that says so. A limiter that never lights is one the user can trust is
    /// staying out of the way; one that is lit constantly is the signal that
    /// something upstream is too hot.
    public var isLimiting: Bool {
        limiterReductionDecibels > 0.1
    }

    // MARK: - Compressor

    /// The gain-reduction meter's needle position, 0…1. Unlike `VUMeter`'s
    /// hand-placed scale, this is a straight line — 0 dB reduction rests at
    /// the right (`1`), and reduction swings the needle left toward `0` as
    /// it deepens. `20` dB is where the printed scale ends; anything past it
    /// pins rather than running off the face.
    public var compressorGainReductionPosition: Double {
        1 - min(max(Double(compressorReductionDecibels), 0) / 20, 1)
    }

    /// The reading beside the meter, always shown as a cut.
    public var compressorGainReductionDisplay: String {
        "−\(compressorReductionDecibels.formatted(.number.precision(.fractionLength(1))))"
    }

    // MARK: - Sound Field Processor

    /// The preset picker's chips.
    public var reverbPresetItems: [SelectorRow.Item] {
        ReverbPreset.allCases.map { SelectorRow.Item(id: $0.rawValue, label: $0.displayName) }
    }

    public func selectReverbPreset(id: String) {
        guard let preset = ReverbPreset(rawValue: id) else { return }
        self.reverbPreset = preset
    }

    /// The mix knob's readout, as a percentage — "0…1" means nothing beside
    /// a knob; "0…100%" is what a wet/dry control has always read.
    public var reverbWetDisplay: String {
        "\(Int((parameters.reverbWetAmount * 100).rounded()))"
    }

    /// The latency this preset adds, for the readout — pre-delay plus
    /// processing is a lip-sync risk on video, so this is shown plainly
    /// rather than left to be discovered. A property of which preset is
    /// selected, not of anything the engine measures, so it needs no round
    /// trip to the audio thread.
    public var reverbLatencyDisplay: String {
        "\(Int(parameters.reverbPreset.latencyMilliseconds.rounded()))"
    }

    // MARK: - Sound Field Processor: echo

    /// The preset picker's chips.
    public var delayPresetItems: [SelectorRow.Item] {
        DelayPreset.allCases.map { SelectorRow.Item(id: $0.rawValue, label: $0.displayName) }
    }

    public func selectDelayPreset(id: String) {
        guard let preset = DelayPreset(rawValue: id) else { return }
        self.delayPreset = preset
    }

    /// The mix knob's readout, as a percentage — same convention
    /// `reverbWetDisplay` uses.
    public var delayWetDisplay: String {
        "\(Int((parameters.delayWetAmount * 100).rounded()))"
    }

    /// The preset's own tap time, for the readout. Not "latency" the way
    /// `reverbLatencyDisplay` reports one — the dry signal passes straight
    /// through untouched, only the wet echo is delayed — so this reads
    /// "Time", the number that actually describes what the effect does.
    public var delayTimeDisplay: String {
        "\(Int(parameters.delayPreset.timeMilliseconds.rounded()))"
    }

    // MARK: - Sound Field Processor: width

    /// The width knob's readout, as a percentage — 100% is unity, matching
    /// the knob's own centre detent.
    public var stereoWidthDisplay: String {
        "\(Int((parameters.stereoWidth * 100).rounded()))"
    }

    // MARK: - Sound Field Processor: crossfeed

    public var crossfeedAmountDisplay: String {
        "\(Int((parameters.crossfeedAmount * 100).rounded()))"
    }

    /// The volume setting in decibels, for the readout beside the knob.
    public var volumeDisplay: String { parameters.volumeDisplay }

    /// Preamp trim, signed, for the readout beside its knob.
    public var preampDisplay: String {
        let value = parameters.preampDecibels
        let text = value.formatted(.number.precision(.fractionLength(1)))
        return value > 0 ? "+\(text)" : text
    }

    /// Output peak in decibels, without a unit — the readout adds one.
    public var peakDisplay: String {
        let decibels = max(meterLeft.decibels, meterRight.decibels)
        guard decibels > -.infinity else { return "−∞" }
        return decibels.formatted(.number.precision(.fractionLength(1)))
    }

    /// Phase correlation, signed — "+1.00", "−0.35" — the same convention
    /// `preampDisplay` uses for a value that can land on either side of zero.
    public var correlationDisplay: String {
        let text = correlation.value.formatted(.number.precision(.fractionLength(2)))
        return correlation.value > 0 ? "+\(text)" : text
    }

    /// Balance as a short legend — "L 40", "CTR", "R 15".
    public var balanceDisplay: String {
        let value = parameters.balance
        guard abs(value) >= 0.005 else { return "CTR" }
        let percent = Int((abs(value) * 100).rounded())
        return value < 0 ? "L \(percent)" : "R \(percent)"
    }

    /// Show the library in Finder.
    public func revealLibrary() {
        NSWorkspace.shared.selectFile(
            nil, inFileViewerRootedAtPath: store.directoryPath
        )
    }

    /// Back to flat, keeping the bypass state — resetting the EQ and silently
    /// un-bypassing would be a surprise.
    public func resetParameters() {
        update { parameters in
            let wasBypassed = parameters.isBypassed
            parameters = .flat
            parameters.isBypassed = wasBypassed
        }
    }

    /// True when every control is at its neutral position.
    public var isFlat: Bool {
        parameters.bandGains.allSatisfy { $0 == 0 }
            && parameters.preampDecibels == 0
            && parameters.balance == 0
            && parameters.boostDepthDecibels == 0
            && parameters.toneBassDecibels == 0
            && parameters.toneTrebleDecibels == 0
    }

    // MARK: - The shell

    @ObservationIgnored let hotKeys = HotKeyMonitor()
    @ObservationIgnored var isShellStarted = false

    /// Called when something asks for the rack window to come forward — the
    /// ⌥⌘R shortcut, or the menu bar's own item. Set by the App target, which
    /// is the only layer that knows what a scene is; nothing here opens a
    /// window itself.
    @ObservationIgnored public var showWindow: (() -> Void)?

    /// Whether the system has Rack registered to open at login.
    ///
    /// A mirror of `LoginItem.isEnabled` rather than the truth itself — the
    /// system owns that — kept as stored state only so a view has something
    /// observable to read. Always written by reading the system back, never by
    /// assuming the request worked.
    public internal(set) var opensAtLogin: Bool = LoginItem.isEnabled

    /// Whether Rack hides its Dock icon and lives in the menu bar alone.
    ///
    /// Done at runtime with `setActivationPolicy` rather than by shipping
    /// `LSUIElement` in the bundle, which is the same decision made at build
    /// time and therefore not the user's. An amplifier that has been put away
    /// in the menu bar should be able to come back out without reinstalling
    /// it.
    public var isMenuBarOnly: Bool = false {
        didSet {
            guard isMenuBarOnly != oldValue else { return }
            if isShellStarted {
                applyActivationPolicy()
                if !isMenuBarOnly { showWindow?() }
            }
            noteInteraction()
        }
    }

    let tap = SystemAudioTap()

    // `@ObservationIgnored` because no view observes a task handle, and
    // because @Observable rewrites tracked properties into computed ones,
    // which cannot carry an isolation annotation.
    //
    // `nonisolated(unsafe)` so that `deinit` — which is not main-actor
    // isolated — can cancel them. Safe for the usual reason: deinit runs only
    // once the last reference is gone, so nothing else can be touching these.
    // Every other access is on the main actor.
    @ObservationIgnored var startingAt: ContinuousClock.Instant?
    @ObservationIgnored nonisolated(unsafe) var stateTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) var pollTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) var slowPollSleep: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) var hardwareRefreshTask: Task<Void, Never>?
    @ObservationIgnored var captureTask: Task<Void, Never>?
    @ObservationIgnored var monitoringMode: MonitoringMode?
    @ObservationIgnored var lastHardwareRevision: UInt64?
    @ObservationIgnored var lastProcessRevision: UInt64?
    @ObservationIgnored var hasHardwareSnapshot = false

    public init(store: PresetStore = PresetStore()) {
        self.store = store
        observeStateChanges()

        presets = store.loadPresets()
        rules = store.loadRules()

        // Settings are restored before anything starts, so the first buffer
        // rendered is already the user's sound rather than a flat one they
        // then watch snap into place.
        let state = store.loadState()
        activePresetID = state.activePresetID
        appMix = state.appMix
        parameters = state.parameters.normalised()
        let restoredTheme = ThemeRegistry.theme(id: state.themeID)
        themeID = restoredTheme.id
        theme = restoredTheme
        analyzerMode = state.analyzerMode.flatMap(AnalyzerMode.init(rawValue:)) ?? .spectrum
        isIdleTimeoutEnabled = state.isIdleTimeoutEnabled ?? true
        panelOrder = Self.restoredPanelOrder(from: state.panelOrder)
        if let savedEnabled = state.enabledPanels {
            enabledPanels = Set(savedEnabled.compactMap(RackPanelKind.init(rawValue:)))
                .union([.amplifier])
        }
        if let savedFullWidth = state.fullWidthPanels {
            fullWidthPanels = Set(savedFullWidth.compactMap(RackPanelKind.init(rawValue:)))
        }
        if let savedFullHeight = state.fullHeightPanels {
            fullHeightPanels = Set(savedFullHeight.compactMap(RackPanelKind.init(rawValue:)))
        }
        isMenuBarOnly = state.isMenuBarOnly ?? false
        micMonitor = state.micMonitor ?? MicMonitor()
        isPoweredOn = state.isPoweredOn ?? true
        refreshResponseCurve()

        updateMonitoring()
        let initialDevices = Task.detached(priority: .utility) { AudioDevices.allDevices() }
        Task { [weak self] in
            let devices = await initialDevices.value
            guard let self, !self.hasHardwareSnapshot else { return }
            if self.outputDevices != devices.outputs { self.outputDevices = devices.outputs }
            if self.inputDevices != devices.inputs { self.inputDevices = devices.inputs }
        }

        foregroundAppBundleID = foregroundMonitor.currentBundleID
        foregroundMonitor.onChange = { [weak self] bundleID in
            guard let self else { return }
            self.foregroundAppBundleID = bundleID
            self.evaluateAutoSwitch()
        }
        foregroundMonitor.start()

        // The audio engine starts independently of the Rack window and shell.
        if isPoweredOn { start() }
    }

    deinit {
        stateTask?.cancel()
        pollTask?.cancel()
        slowPollSleep?.cancel()
        hardwareRefreshTask?.cancel()
        stateSaveTask?.cancel()
    }

}
