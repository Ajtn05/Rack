import Foundation

/// One published set of band levels.
///
/// `sequence` is what lets a consumer poll faster than this is produced and
/// still do nothing when there is nothing new — which is the difference
/// between a display that updates thirty times a second and one that redraws
/// sixty times a second to show the same thing twice.
public struct SpectrumFrame: Sendable, Equatable {
    public let sequence: UInt64

    /// One level per band, in dBFS. `-.infinity` for silence.
    public let bandsDecibels: [Float]

    public static let empty = SpectrumFrame(sequence: 0, bandsDecibels: [])
}

/// Runs the analyzer off the audio thread on demand when the caller polls.
///
/// Lazily allocates its FFT setup and scratch buffer on first enable, so modes
/// that do not display a spectrum allocate nothing. Synchronized by `lock`
/// instead of running a separate background timer, eliminating redundant
/// wakeups while `stop()` guarantees any in-flight transform has finished before
/// `TapSession` frees the ring.
final class SpectrumEngine: @unchecked Sendable {
    private let ring: SpectrumRing

    /// Guards `analyzer`, `scratch`, `scratchCount`, `frame`, `sequence`,
    /// `lastWritten`, and `sampleRate`. Never acquired by the audio thread.
    private let lock = NSLock()
    private var analyzer: SpectrumAnalyzer?
    private var scratch: UnsafeMutablePointer<Float>?
    private var scratchCount = 0

    private var frame = SpectrumFrame.empty
    private var sequence: UInt64 = 0
    private var lastWritten: UInt64 = 0

    /// The rate the ring's samples were captured at. Changed by `retune`.
    private var sampleRate: Double

    init(ring: SpectrumRing, sampleRate: Double) {
        self.ring = ring
        self.sampleRate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
    }

    deinit {
        stop()
        lock.lock()
        scratch?.deinitialize(count: scratchCount)
        scratch?.deallocate()
        scratch = nil
        scratchCount = 0
        analyzer = nil
        lock.unlock()
    }

    // MARK: - Control

    /// Whether the audio thread captures and this engine transforms.
    ///
    /// Off is genuinely off: the IOProc stops writing, `lastWritten` resets,
    /// and the last frame is cleared so a display cannot show a stale spectrum
    /// of audio that is no longer playing.
    var isEnabled: Bool {
        get { ring.isEnabled }
        set {
            lock.lock()
            defer { lock.unlock() }
            guard newValue != ring.isEnabled else { return }
            ring.isEnabled = newValue
            if newValue {
                ensureAnalyzerAllocated()
            } else {
                lastWritten = 0
                sequence &+= 1
                frame = SpectrumFrame(sequence: sequence, bandsDecibels: [])
            }
        }
    }

    func retune(to newSampleRate: Double) {
        guard newSampleRate.isFinite, newSampleRate > 0 else { return }
        lock.lock()
        sampleRate = newSampleRate
        lock.unlock()
    }

    /// Disable capture and wait for any in-flight poll to finish before the
    /// ring is freed.
    func stop() {
        lock.lock()
        ring.isEnabled = false
        lastWritten = 0
        lock.unlock()
    }

    // MARK: - The analysis pass

    /// Compute and return a spectrum frame if new samples arrived since
    /// `lastWritten`, or an unseen frame if `frame.sequence > clientSequence`.
    func pollFrame(after clientSequence: UInt64) -> SpectrumFrame? {
        lock.lock()
        defer { lock.unlock() }

        guard ring.isEnabled else {
            return frame.sequence > clientSequence ? frame : nil
        }

        ensureAnalyzerAllocated()
        guard let analyzer, let scratch, scratchCount > 0 else {
            return (!frame.bandsDecibels.isEmpty && frame.sequence > clientSequence) ? frame : nil
        }

        switch ring.snapshot(into: scratch, count: scratchCount, after: lastWritten) {
        case .unavailable:
            return (!frame.bandsDecibels.isEmpty && frame.sequence > clientSequence) ? frame : nil

        case .unchanged:
            return frame.sequence > clientSequence ? frame : nil

        case .silent(let written):
            lastWritten = written
            sequence &+= 1
            frame = SpectrumFrame(sequence: sequence, bandsDecibels: SpectrumAnalyzer.silentLevels)
            return frame

        case .signal(let written):
            lastWritten = written
            let bands = analyzer.analyse(scratch, sampleRate: sampleRate)
            sequence &+= 1
            frame = SpectrumFrame(sequence: sequence, bandsDecibels: bands)
            return frame
        }
    }

    private func ensureAnalyzerAllocated() {
        guard analyzer == nil else { return }
        guard let created = SpectrumAnalyzer() else { return }
        let count = created.size
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: count)
        buffer.initialize(repeating: 0, count: count)
        analyzer = created
        scratch = buffer
        scratchCount = count
    }
}
