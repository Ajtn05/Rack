import CoreAudio
import Foundation

/// One process that Core Audio knows how to route audio for.
public struct AudioProcessInfo: Identifiable, Equatable, Sendable {
    /// The Core Audio object, which is what a tap description refers to. Not
    /// stable across launches — the process ID and bundle ID are the durable
    /// identifiers.
    public let objectID: AudioObjectID

    public let processID: pid_t

    /// Nil for processes that have no bundle — command-line tools, some helper
    /// executables. The brief for this phase is explicit that the mapping is
    /// not always one to one, so this has to be allowed to be missing rather
    /// than guessed at.
    public let bundleID: String?

    /// Best available display name: the bundle's name if we can resolve one,
    /// otherwise the bundle ID, otherwise the process ID.
    public let displayName: String

    /// Whether the process is currently sending audio to a device. A process
    /// object exists for anything that has *ever* played, so this is what
    /// separates "Music is playing" from "Music is open".
    public let isPlaying: Bool

    public var id: AudioObjectID { objectID }

    public init(
        objectID: AudioObjectID,
        processID: pid_t,
        bundleID: String?,
        displayName: String,
        isPlaying: Bool
    ) {
        self.objectID = objectID
        self.processID = processID
        self.bundleID = bundleID
        self.displayName = displayName
        self.isPlaying = isPlaying
    }
}

/// Enumerates the processes Core Audio can tap.
public enum AudioProcesses {
    private struct Metadata: Sendable {
        let processID: pid_t
        let bundleID: String?
        let displayName: String
    }

    private final class MetadataCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [AudioObjectID: Metadata] = [:]
        private var generation: UInt64 = 0

        func snapshotAndPrune(
            keeping liveObjectIDs: [AudioObjectID]
        ) -> (entries: [AudioObjectID: Metadata], generation: UInt64) {
            let liveSet = Set(liveObjectIDs)
            lock.lock()
            defer { lock.unlock() }
            entries = entries.filter { liveSet.contains($0.key) }
            return (entries, generation)
        }

        func merge(_ newlyResolved: [AudioObjectID: Metadata], expectedGeneration: UInt64) {
            lock.lock()
            defer { lock.unlock() }
            guard generation == expectedGeneration else { return }
            for (objectID, metadata) in newlyResolved {
                entries[objectID] = metadata
            }
        }

        func invalidate() {
            lock.lock()
            entries.removeAll()
            generation &+= 1
            lock.unlock()
        }
    }

    private static let cache = MetadataCache()

    /// Clear cached process metadata when `kAudioHardwarePropertyProcessObjectList`
    /// changes so reused Core Audio object IDs cannot keep stale metadata.
    static func invalidateMetadataCache() {
        cache.invalidate()
    }

    /// Every process object the system currently knows about.
    ///
    /// Includes processes that are not making a sound right now; filter on
    /// `isPlaying` for the ones that are.
    public static func all() -> [AudioProcessInfo] {
        let objectIDs: [AudioObjectID]
        do {
            objectIDs = try AudioProperty.readArray(
                AudioDevices.systemObject,
                AudioProperty.address(kAudioHardwarePropertyProcessObjectList),
                of: AudioObjectID.self,
                context: "listing audio processes"
            )
        } catch {
            return []
        }

        let (cachedSnapshot, generation) = cache.snapshotAndPrune(keeping: objectIDs)
        var newlyResolved: [AudioObjectID: Metadata] = [:]
        var results: [AudioProcessInfo] = []
        results.reserveCapacity(objectIDs.count)

        for objectID in objectIDs {
            let metadata: Metadata
            if let cached = cachedSnapshot[objectID] {
                metadata = cached
            } else if let fetched = fetchMetadata(for: objectID) {
                metadata = fetched
                newlyResolved[objectID] = fetched
            } else {
                continue
            }

            results.append(
                AudioProcessInfo(
                    objectID: objectID,
                    processID: metadata.processID,
                    bundleID: metadata.bundleID,
                    displayName: metadata.displayName,
                    isPlaying: isRunningOutput(objectID)
                )
            )
        }

        if !newlyResolved.isEmpty {
            cache.merge(newlyResolved, expectedGeneration: generation)
        }
        return results
    }

    /// Read what we can about one process object.
    ///
    /// Returns nil only when the process has no PID, which means the object is
    /// already stale — the list and the objects in it can disagree, because a
    /// process may exit between the two reads.
    public static func info(for objectID: AudioObjectID) -> AudioProcessInfo? {
        guard let metadata = fetchMetadata(for: objectID) else { return nil }

        return AudioProcessInfo(
            objectID: objectID,
            processID: metadata.processID,
            bundleID: metadata.bundleID,
            displayName: metadata.displayName,
            isPlaying: isRunningOutput(objectID)
        )
    }

    private static func fetchMetadata(for objectID: AudioObjectID) -> Metadata? {
        guard
            let processID: pid_t = try? AudioProperty.read(
                objectID,
                AudioProperty.address(kAudioProcessPropertyPID),
                context: "reading a process ID"
            )
        else { return nil }

        let rawBundleID = try? AudioProperty.readString(
            objectID,
            AudioProperty.address(kAudioProcessPropertyBundleID),
            context: "reading a process bundle ID"
        )
        let bundleID = rawBundleID.flatMap { $0.isEmpty ? nil : $0 }

        return Metadata(
            processID: processID,
            bundleID: bundleID,
            displayName: displayName(bundleID: bundleID, processID: processID)
        )
    }

    private static func isRunningOutput(_ objectID: AudioObjectID) -> Bool {
        let isPlaying: UInt32 = (try? AudioProperty.read(
            objectID,
            AudioProperty.address(kAudioProcessPropertyIsRunningOutput),
            context: "reading whether a process is playing"
        )) ?? 0
        return isPlaying != 0
    }

    /// A name a person can recognise.
    ///
    /// Bundle IDs are reversed-DNS and the last component is usually the app
    /// name, which is good enough and needs no lookup. Falling back to the PID
    /// is deliberate: the brief calls for exposing the raw process list when
    /// the mapping is not one to one, and a bare PID is more honest than a
    /// guessed name.
    static func displayName(bundleID: String?, processID: pid_t) -> String {
        guard let bundleID, !bundleID.isEmpty else { return "PID \(processID)" }
        guard let last = bundleID.split(separator: ".").last, !last.isEmpty else {
            return bundleID
        }
        return String(last)
    }
}
