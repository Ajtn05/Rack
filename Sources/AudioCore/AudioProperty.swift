import CoreAudio
import Foundation

/// Thin wrappers over `AudioObjectGetPropertyData` and friends.
///
/// Every Core Audio property read is the same six lines of address setup, size
/// juggling and status checking. Written out at each call site it buries the
/// interesting part, and each copy is a chance to get the scope wrong. These
/// helpers run off the audio thread only — they allocate.
enum AudioProperty {
    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func exists(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        return AudioObjectHasProperty(objectID, &address)
    }

    /// Read a fixed-size value property into `T`.
    ///
    /// Uses stack-allocated temporary storage to avoid per-read heap
    /// allocations. Only for trivial value types — `CFString` and other
    /// CoreFoundation objects must use dedicated helpers such as `readString`.
    static func read<T>(
        _ objectID: AudioObjectID,
        _ address: AudioObjectPropertyAddress,
        as type: T.Type = T.self,
        context: String? = nil
    ) throws -> T {
        var address = address
        var size = UInt32(MemoryLayout<T>.size)
        return try withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { buffer in
            guard let base = buffer.baseAddress else {
                throw CoreAudioError(
                    operation: "AudioObjectGetPropertyData",
                    status: kAudioHardwareUnspecifiedError,
                    context: context
                )
            }
            try AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, base)
                .orThrow("AudioObjectGetPropertyData", context)
            return base.pointee
        }
    }

    /// Read a property whose value is a CFString — device UIDs and names.
    ///
    /// Core Audio hands back a +1 reference; receiving it via `Unmanaged`
    /// and calling `takeRetainedValue()` balances the retain count without
    /// leaking or touching uninitialized reference memory.
    static func readString(
        _ objectID: AudioObjectID,
        _ address: AudioObjectPropertyAddress,
        context: String? = nil
    ) throws -> String {
        var value: Unmanaged<CFString>?
        var address = address
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        try withUnsafeMutablePointer(to: &value) { pointer in
            try AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
                .orThrow("AudioObjectGetPropertyData", context)
        }
        guard let unmanaged = value else {
            throw CoreAudioError(
                operation: "AudioObjectGetPropertyData",
                status: kAudioHardwareUnspecifiedError,
                context: context
            )
        }
        return unmanaged.takeRetainedValue() as String
    }

    /// Read a variable-size property as an array of `T`.
    static func readArray<T>(
        _ objectID: AudioObjectID,
        _ address: AudioObjectPropertyAddress,
        of type: T.Type = T.self,
        context: String? = nil
    ) throws -> [T] {
        var address = address
        var size: UInt32 = 0
        try AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size)
            .orThrow("AudioObjectGetPropertyDataSize", context)

        let elementStride = MemoryLayout<T>.stride
        guard elementStride > 0 else { return [] }
        let count = Int(size) / elementStride
        guard count > 0 else { return [] }

        return try Array<T>(unsafeUninitializedCapacity: count) { buffer, initializedCount in
            initializedCount = 0
            guard let base = buffer.baseAddress else { return }
            var readSize = UInt32(count * elementStride)
            try AudioObjectGetPropertyData(objectID, &address, 0, nil, &readSize, base)
                .orThrow("AudioObjectGetPropertyData", context)
            initializedCount = min(count, Int(readSize) / elementStride)
        }
    }

    /// Total channel count across every stream in `scope`.
    ///
    /// `kAudioDevicePropertyStreamConfiguration` returns a variable-length
    /// `AudioBufferList`, so this cannot go through `read`.
    static func channelCount(
        _ objectID: AudioObjectID,
        scope: AudioObjectPropertyScope,
        context: String? = nil
    ) throws -> Int {
        var address = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        try AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size)
            .orThrow("AudioObjectGetPropertyDataSize", context)
        guard size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }

        return try withUnsafeTemporaryAllocation(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        ) { raw in
            guard let base = raw.baseAddress else { return 0 }
            var readSize = size
            try AudioObjectGetPropertyData(objectID, &address, 0, nil, &readSize, base)
                .orThrow("AudioObjectGetPropertyData", context)
            guard readSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }

            let list = UnsafeMutableAudioBufferListPointer(
                base.assumingMemoryBound(to: AudioBufferList.self)
            )
            return list.reduce(0) { $0 + Int($1.mNumberChannels) }
        }
    }
}
