import RackRealtime

/// Cumulative meter totals. The control side subtracts its previous snapshot
/// instead of clearing shared sums while the audio thread is adding to them.
struct MeterTotals {
    var leftMagnitude: Double = 0
    var rightMagnitude: Double = 0
    var leftCount: UInt64 = 0
    var rightCount: UInt64 = 0
    var lr: Double = 0
    var ll: Double = 0
    var rr: Double = 0

    func vu(since previous: MeterTotals) -> (leftAverage: Float, rightAverage: Float) {
        let countLeft = leftCount &- previous.leftCount
        let countRight = rightCount &- previous.rightCount
        return (
            countLeft > 0 ? Float((leftMagnitude - previous.leftMagnitude) / Double(countLeft)) : 0,
            countRight > 0 ? Float((rightMagnitude - previous.rightMagnitude) / Double(countRight)) : 0
        )
    }

    func correlation(since previous: MeterTotals) -> Float {
        let sumLR = lr - previous.lr
        let sumLL = ll - previous.ll
        let sumRR = rr - previous.rr
        guard sumLL > 0, sumRR > 0 else { return 0 }
        return Float(min(max(sumLR / (sumLL * sumRR).squareRoot(), -1), 1))
    }
}

/// The standalone drains can advance independently. The combined drain
/// advances both with one assignment from the same coherent snapshot.
struct MeterBaselines {
    var vu = MeterTotals()
    var correlation = MeterTotals()
}

extension UnsafeMutablePointer<TapRenderContext> {
    /// The audio writer never retries. This non-realtime reader makes a
    /// bounded number of attempts at a coherent snapshot, then defers the
    /// reading to the next poll if a render keeps overlapping it.
    func meterSnapshot() -> MeterTotals? {
        for _ in 0..<4 {
            let before = rack_u64_load_acquire(&pointee.meterVersion)
            guard before & 1 == 0 else { continue }
            let totals = MeterTotals(
                leftMagnitude: Double(bitPattern: rack_u64_load(&pointee.vuMagnitudeSumLeftBits)),
                rightMagnitude: Double(bitPattern: rack_u64_load(&pointee.vuMagnitudeSumRightBits)),
                leftCount: rack_u64_load(&pointee.vuSampleCountLeft),
                rightCount: rack_u64_load(&pointee.vuSampleCountRight),
                lr: Double(bitPattern: rack_u64_load(&pointee.correlationSumLRBits)),
                ll: Double(bitPattern: rack_u64_load(&pointee.correlationSumLLBits)),
                rr: Double(bitPattern: rack_u64_load(&pointee.correlationSumRRBits))
            )
            // A payload load that sees a concurrent commit synchronizes
            // with the release fence before its stores, exposing its odd
            // version to this final check.
            rack_fence_acquire()
            if rack_u64_load(&pointee.meterVersion) == before { return totals }
        }
        return nil
    }

    /// Realtime, sole writer. The version is open only for the seven stores,
    /// after all sample processing and running-total updates have finished.
    @inline(__always)
    func publishMeterTotals() {
        let totals = pointee.localMeterTotals
        let version = pointee.localMeterVersion
        rack_u64_store(&pointee.meterVersion, version &+ 1)
        rack_fence_release()
        rack_u64_store(&pointee.vuMagnitudeSumLeftBits, totals.leftMagnitude.bitPattern)
        rack_u64_store(&pointee.vuMagnitudeSumRightBits, totals.rightMagnitude.bitPattern)
        rack_u64_store(&pointee.vuSampleCountLeft, totals.leftCount)
        rack_u64_store(&pointee.vuSampleCountRight, totals.rightCount)
        rack_u64_store(&pointee.correlationSumLRBits, totals.lr.bitPattern)
        rack_u64_store(&pointee.correlationSumLLBits, totals.ll.bitPattern)
        rack_u64_store(&pointee.correlationSumRRBits, totals.rr.bitPattern)
        rack_u64_store_release(&pointee.meterVersion, version &+ 2)
        pointee.localMeterVersion = version &+ 2
    }
}
