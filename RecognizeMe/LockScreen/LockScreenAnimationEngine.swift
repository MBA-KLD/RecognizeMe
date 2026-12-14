// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenAnimationEngine.swift
//  RecognizeMe
//
//  Frame-accurate lock-screen island choreography & geometry engine rebuilt directly from
//  Alcove 1.7.7 runtime presentation-layer ground truth (Reports 66 & 67):
//  - Three-stage lock/unlock choreography:
//      * Lock (from rest) : LockPanel instant at +60 ms -> gap -> geometry + glyph mount at +313 ms
//                           (179x32 -> 253x32, +74 pt, TSV keyframe playback, zero overshoot, settle 533..550 ms;
//                            direct parent ~600 ms fade-in, 2nd ancestor ~500 ms fade-in).
//      * Unlock           : LockPanel instant off at +199 ms -> gap -> horizontal retract at +565 ms
//                           (253x32 -> 179x32, TSV keyframe playback, zero overshoot, settle 567 ms);
//                           direct parent stays 1.0, 2nd ancestor fades out starting +25 ms after geometry
//                           start (+590 ms -> 0.00), glyph layer removed (not faded) at settle + 266 ms.
//                           `unlock.caf` fires on geometry start frame (+565 ms).
//      * Interrupts       : Unlock during lock never cancels or resets to zero — lock expansion completes
//                           toward 253 before smooth turnaround via additive composition into retraction.
//      * Rest & Wake      : 179x32 rest & 253x32 lock-rest are strictly static (zero micro-motion).
//                           Wake while already locked renders 253x32 terminal state on frame 1.
//

import CoreGraphics
import Foundation

// MARK: - Calibrated Timing Constants (Reports 66 & 67)

nonisolated enum AlcoveLockTiming {
    /// Reference sampling cadence of the Alcove runtime TSV tables (60 Hz = 16.6667 ms/frame).
    static let referenceFrameDurationMs: Double = 1000.0 / 60.0

    // MARK: Lock from Rest (179x32 -> 253x32)
    /// Instant LockPanel appearance after LOCK event (`lock_rest_1/2/3`: 57/62/61 ms -> +60 ms, ≤1 frame, no fade).
    static let lockFromRestPanelAppearMs: Double = 60.0
    /// Geometry & lock-glyph onset after LOCK event (`lock_rest_1/2/3`: 300/332/308 ms -> +313 ms).
    static let lockFromRestGeometryDelayMs: Double = 313.0
    /// Nominal settle duration of lock-from-rest geometry (533 ms to within 0.6 pt, exact 1.0 snap at 550 ms).
    static let lockFromRestSettleMs: Double = 550.0
    /// Direct parent layer opacity fade-in duration (~600 ms, `lock_rest_1.tsv`).
    static let lockGlyphDirectParentFadeInMs: Double = 600.0

    // MARK: Unlock (253x32 -> 179x32)
    /// Instant LockPanel disappearance after UNLOCK event (`lock_rest_1/2/3`: 214/195/187 ms -> +199 ms, ≤1 frame, no fade).
    static let unlockPanelDisappearMs: Double = 199.0
    /// Pure horizontal retraction onset after UNLOCK event (`lock_rest_1/2/3`: 581/561/554 ms -> +565 ms).
    static let unlockGeometryDelayMs: Double = 565.0
    /// Pure horizontal retraction settle duration (`lock_rest_1/2/3`: 567 ms, exact landing at 179x32).
    static let unlockSettleMs: Double = 566.6667
    /// Delay after unlock geometry start before the 2nd ancestor begins fading out (+25 ms -> +590 ms rel UNLOCK).
    static let unlockGlyphSecondAncestorFadeDelayAfterGeometryMs: Double = 25.0
    /// Duration for the 2nd ancestor fade-out to reach 0.00 (`lockpanel_ancestor.tsv`: +590.5 -> +923.9 ms = 333.3 ms).
    static let unlockGlyphSecondAncestorFadeDurationMs: Double = 333.3333
    /// Delay after geometry settle before lock glyph layer is removed (not faded) (`lock_rest_1/2/3`: +265.8..+267.0 ms ≈ +266 ms).
    static let unlockGlyphRemoveAfterSettleMs: Double = 265.5
}

// MARK: - Normalized 60 Hz TSV Keyframe Tables

nonisolated enum AlcoveLockKeyframes {
    /// Consensus normalized progress `0 -> 1` for Lock from Rest (`179x32 -> 253x32`, 34 frames @ 60 Hz, 0..550 ms).
    /// Strictly monotonic, zero overshoot.
    static let lockRest: [Double] = [
        0.0220, 0.0749, 0.1427, 0.2220, 0.3047, 0.3784, 0.4510, 0.5194,
        0.5820, 0.6390, 0.6880, 0.7283, 0.7672, 0.8013, 0.8304, 0.8553,
        0.8770, 0.8969, 0.9115, 0.9251, 0.9375, 0.9467, 0.9548, 0.9620,
        0.9679, 0.9731, 0.9773, 0.9810, 0.9840, 0.9866, 0.9886, 0.9907,
        0.9920, 1.0000,
    ]

    /// Consensus normalized progress `0 -> 1` for Unlock (`253x32 -> 179x32`, 35 frames @ 60 Hz, 0..566.7 ms).
    /// Strictly monotonic, zero overshoot.
    static let unlock: [Double] = [
        0.0394, 0.1124, 0.2059, 0.2972, 0.3968, 0.4737, 0.5437, 0.5960,
        0.6547, 0.7003, 0.7417, 0.7764, 0.8050, 0.8335, 0.8558, 0.8751,
        0.8922, 0.9072, 0.9204, 0.9298, 0.9401, 0.9482, 0.9547, 0.9612,
        0.9662, 0.9709, 0.9753, 0.9782, 0.9812, 0.9839, 0.9861, 0.9878,
        0.9896, 0.9911, 1.0000,
    ]

    /// Lock glyph direct-parent opacity fade-in (`0 -> 1` over 600 ms, 37 frames @ 60 Hz).
    static let glyphDirectParentFadeIn: [Double] = [
        0.0224, 0.0556, 0.1002, 0.1680, 0.2269, 0.3020, 0.3647, 0.4260,
        0.4910, 0.5522, 0.6063, 0.6501, 0.6928, 0.7358, 0.7705, 0.7997,
        0.8269, 0.8512, 0.8710, 0.8896, 0.9067, 0.9202, 0.9315, 0.9423,
        0.9496, 0.9575, 0.9640, 0.9695, 0.9742, 0.9780, 0.9790, 0.9810,
        0.9840, 0.9870, 0.9890, 0.9910, 1.0000,
    ]

    /// Lock glyph 2nd-ancestor opacity fade-in (`0 -> 1` over 500 ms, 31 frames @ 60 Hz).
    static let glyphSecondAncestorFadeIn: [Double] = [
        0.0447, 0.1259, 0.2195, 0.3154, 0.4099, 0.4933, 0.5704, 0.6408,
        0.7007, 0.7497, 0.7916, 0.8291, 0.8588, 0.8834, 0.9047, 0.9216,
        0.9360, 0.9480, 0.9575, 0.9656, 0.9716, 0.9770, 0.9812, 0.9848,
        0.9878, 0.9900, 0.9917, 0.9933, 0.9947, 0.9958, 1.0000,
    ]

    /// Unlock 2nd-ancestor opacity fade-out (`1.00 -> 0.94 -> 0.22 -> 0.00` over 333.3 ms, 21 frames @ 60 Hz).
    static let glyphSecondAncestorFadeOut: [Double] = [
        0.9400, 0.7600, 0.6400, 0.5000, 0.3800, 0.2900, 0.2200, 0.1600,
        0.1190, 0.0900, 0.0700, 0.0500, 0.0400, 0.0300, 0.0200, 0.0200,
        0.0100, 0.0100, 0.0100, 0.0100, 0.0000,
    ]

    /// Evaluates a 60 Hz keyframe table at `elapsedMs` relative to its first moving frame (`index 0`).
    /// For `-frameDurationMs < elapsedMs < 0`, smoothly ramps from `startValue` to `table[0]`.
    static func evaluate(
        _ table: [Double],
        elapsedMs: Double,
        startValue: Double = 0.0
    ) -> Double {
        guard !table.isEmpty else { return startValue }
        let dt = AlcoveLockTiming.referenceFrameDurationMs
        if elapsedMs <= -dt {
            return startValue
        }
        if elapsedMs < 0.0 {
            let u = (elapsedMs + dt) / dt
            return startValue + (table[0] - startValue) * u
        }
        let idxFloat = elapsedMs / dt
        let idx = Int(floor(idxFloat))
        if idx >= table.count - 1 {
            return table[table.count - 1]
        }
        let frac = idxFloat - Double(idx)
        return table[idx] + (table[idx + 1] - table[idx]) * frac
    }
}

// MARK: - Evaluated Frame Snapshot

nonisolated struct LockScreenAnimationFrame: Equatable, Sendable {
    let timestampMs: Double

    /// Normalized lock-pill progress (`0` = rest, `1` = lock pill).
    let lockProgress: Double

    /// Derived continuous-curvature silhouette dimensions for `AlcoveIslandShape`.
    let bodyWidth: CGFloat
    let bodyHeight: CGFloat
    let topShoulderRadius: CGFloat
    let bottomCornerRadius: CGFloat

    /// Derived outer top-shoulder flare per side (`topShoulderRadius * 1.528665`).
    var topShoulderExtent: CGFloat {
        topShoulderRadius * AlcoveIslandShape.continuousExtentFactor
    }

    /// LockPanel overlay visibility (instantaneous 0/1 transitions at +60 ms on lock, +199 ms on unlock).
    let lockPanelVisible: Bool

    /// Whether the lock + biometric glyph layer tree is mounted (mounts on lock geometry start; removed at settle + 266 ms).
    let glyphLayerMounted: Bool

    /// Direct parent opacity of the lock/biometric glyph layer (~600 ms fade-in on lock; stays 1.0 on unlock).
    let glyphDirectParentOpacity: Double

    /// 2nd ancestor opacity wrapping the direct parent (~500 ms fade-in on lock; fades out +25 ms after unlock geometry onset).
    let glyphSecondAncestorOpacity: Double

    /// One-shot edge trigger: fires on the unlock geometry start frame (+565 ms rel UNLOCK).
    let shouldPlayUnlockSound: Bool

    /// One-shot edge trigger: fires when an unlock choreography finishes removing the glyph layer (settle + 266 ms).
    let didCompleteUnlockSequence: Bool

    /// `true` while any scheduled event or geometric/opacity transition is still in progress.
    let isAnimating: Bool

    /// Effective visual opacity of the lock/biometric content (`directParent * secondAncestor` when mounted).
    var effectiveGlyphOpacity: Double {
        glyphLayerMounted ? (glyphDirectParentOpacity * glyphSecondAncestorOpacity) : 0.0
    }
}

// MARK: - Unified Lock-Screen Animation Engine

/// Pure deterministic horizontal lock/unlock choreography engine for the Lock-Screen Notch Island.
nonisolated final class LockScreenAnimationEngine {
    enum ActiveGeometryMode: Equatable, Sendable {
        /// Static rest (`179x32`) or static lock-rest (`253x32`).
        case settled
        /// Horizontal lock/unlock channel (`lock_rest`, `unlock`, or non-cancelling `interrupt_unlock_lock`).
        case horizontalLockUnlock(
            baseLockProgress: Double,
            lockGeoStartMs: Double?,
            unlockGeoStartMs: Double?
        )
    }

    private(set) var mode: ActiveGeometryMode = .settled

    // Settled channel baseline (used when `mode == .settled`).
    private var settledLockProgress: Double = 0.0

    // Scheduled / active LockPanel instant transitions.
    private var lockPanelVisibleBaseline: Bool = false
    private var pendingLockPanelShowMs: Double? = nil
    private var pendingLockPanelHideMs: Double? = nil

    // Scheduled / active glyph mount & two-level opacity timelines.
    private var glyphMountedBaseline: Bool = false
    private var glyphMountStartMs: Double? = nil
    private var glyphUnlockFadeStartMs: Double? = nil
    private var glyphRemoveMs: Double? = nil

    // One-shot sound & completion triggers.
    private var pendingUnlockSoundMs: Double? = nil
    private var didFireUnlockSound: Bool = false
    private var didEmitUnlockCompletion: Bool = false

    private var lastEvaluatedMs: Double = 0.0

    init() {}

    // MARK: - Instant Snaps (Zero Entrance / Zero Rebuild)

    /// Snaps instantaneously to static resting notch (`179x32`, zero micro-motion, zero entrance animation).
    func snapToRest(atMs nowMs: Double = 0.0) {
        resetTimelines(lockProgress: 0.0, lockPanelVisible: false, glyphMounted: false, atMs: nowMs)
    }

    /// Snaps instantaneously to locked terminal state (`253x32`, full opacity glyphs, LockPanel active).
    /// Used on lock-screen wake while already locked so frame 1 is already terminal state (zero entrance/rebuild).
    func snapToLockedRest(atMs nowMs: Double = 0.0) {
        resetTimelines(lockProgress: 1.0, lockPanelVisible: true, glyphMounted: true, atMs: nowMs)
    }

    private func resetTimelines(
        lockProgress: Double,
        lockPanelVisible: Bool,
        glyphMounted: Bool,
        atMs nowMs: Double
    ) {
        mode = .settled
        settledLockProgress = lockProgress
        lockPanelVisibleBaseline = lockPanelVisible
        pendingLockPanelShowMs = nil
        pendingLockPanelHideMs = nil
        glyphMountedBaseline = glyphMounted
        glyphMountStartMs = nil
        glyphUnlockFadeStartMs = nil
        glyphRemoveMs = nil
        pendingUnlockSoundMs = nil
        didFireUnlockSound = false
        didEmitUnlockCompletion = false
        lastEvaluatedMs = nowMs
    }

    // MARK: - Event Triggers (Three-Stage Choreography & Continuous Interrupts)

    /// Triggers LOCK choreography at `nowMs`: LockPanel +60 ms -> geometry + glyph at +313 ms (`lockRest` keyframes).
    func triggerLock(atMs nowMs: Double) {
        let baseLock = evaluateLockProgress(atMs: nowMs)
        lastEvaluatedMs = nowMs
        pendingLockPanelHideMs = nil
        glyphUnlockFadeStartMs = nil
        glyphRemoveMs = nil
        pendingUnlockSoundMs = nil
        didFireUnlockSound = false
        didEmitUnlockCompletion = false

        // Already locked & settled -> idempotent no-op.
        if case .settled = mode, settledLockProgress >= 0.999, lockPanelVisibleBaseline {
            return
        }

        let geoStart = nowMs + AlcoveLockTiming.lockFromRestGeometryDelayMs
        mode = .horizontalLockUnlock(
            baseLockProgress: baseLock,
            lockGeoStartMs: geoStart,
            unlockGeoStartMs: nil
        )
        pendingLockPanelShowMs = nowMs + AlcoveLockTiming.lockFromRestPanelAppearMs
        glyphMountedBaseline = (baseLock > 0.01 && glyphMountedBaseline)
        glyphMountStartMs = geoStart
    }

    /// Triggers UNLOCK choreography at `nowMs` (never cancels an in-flight lock animation).
    func triggerUnlock(atMs nowMs: Double) {
        let currentLock = evaluateLockProgress(atMs: nowMs)
        let currentPanelVisible = evaluateLockPanelVisible(atMs: nowMs)
        let hasPendingLock: Bool
        switch mode {
        case .horizontalLockUnlock(_, let lockStart, _):
            hasPendingLock = (lockStart != nil)
        case .settled:
            hasPendingLock = false
        }

        guard currentLock > 0.0001 || currentPanelVisible || hasPendingLock || glyphMountedBaseline || glyphMountStartMs != nil else {
            return
        }

        lastEvaluatedMs = nowMs
        let unlockPanelOff = nowMs + AlcoveLockTiming.unlockPanelDisappearMs
        let baseUnlockGeoStart = nowMs + AlcoveLockTiming.unlockGeometryDelayMs
        let effectiveUnlockGeoStart: Double
        if case .horizontalLockUnlock(_, let existingLockStart?, _) = mode {
            // If UNLOCK arrives while lock expand is pending/in-flight, let lock finish climbing near 253
            // (~500 ms after lock geo start) before smoothly turning around into retraction.
            effectiveUnlockGeoStart = max(baseUnlockGeoStart, existingLockStart + 500.0)
        } else {
            effectiveUnlockGeoStart = baseUnlockGeoStart
        }

        let unlockSettle = effectiveUnlockGeoStart + AlcoveLockTiming.unlockSettleMs
        let anc2FadeStart = effectiveUnlockGeoStart + AlcoveLockTiming.unlockGlyphSecondAncestorFadeDelayAfterGeometryMs
        let glyphRemove = unlockSettle + AlcoveLockTiming.unlockGlyphRemoveAfterSettleMs

        pendingLockPanelHideMs = unlockPanelOff
        glyphUnlockFadeStartMs = anc2FadeStart
        glyphRemoveMs = glyphRemove
        pendingUnlockSoundMs = effectiveUnlockGeoStart
        didFireUnlockSound = false
        didEmitUnlockCompletion = false

        switch mode {
        case .horizontalLockUnlock(let baseLock, let existingLockStart, _):
            mode = .horizontalLockUnlock(
                baseLockProgress: baseLock,
                lockGeoStartMs: existingLockStart,
                unlockGeoStartMs: effectiveUnlockGeoStart
            )
        case .settled:
            mode = .horizontalLockUnlock(
                baseLockProgress: max(currentLock, 1.0),
                lockGeoStartMs: nil,
                unlockGeoStartMs: effectiveUnlockGeoStart
            )
        }
    }

    // MARK: - Frame Evaluation

    /// Evaluates the exact frame at `nowMs` for `metrics`, advancing one-shot triggers and settling cleanly
    /// once all active timelines finish.
    func evaluate(atMs nowMs: Double, metrics: LockScreenIslandMetrics) -> LockScreenAnimationFrame {
        lastEvaluatedMs = nowMs
        let lockProgress = evaluateLockProgress(atMs: nowMs)

        let bodyW: CGFloat
        let bodyH: CGFloat
        let topR: CGFloat
        let botR: CGFloat

        if metrics.anchorMode == .physicalNotch {
            let hScale = max(0.75, metrics.notchHeight / 32.0)
            let w = Double(metrics.retractedBodyWidth) + Double(metrics.lockPillExtraWidth) * lockProgress
            let rTop = (5.0 + 3.0 * lockProgress) * Double(hScale)
            let rBot = (10.0 + 1.5 * lockProgress) * Double(hScale)
            bodyW = CGFloat(w)
            bodyH = metrics.retractedHeight
            topR = CGFloat(max(0.0, rTop))
            botR = CGFloat(max(0.0, rBot))
        } else {
            let p = CGFloat(max(0.0, min(1.0, lockProgress)))
            bodyW = metrics.retractedBodyWidth + (metrics.expandedBodyWidth - metrics.retractedBodyWidth) * p
            bodyH = metrics.retractedHeight + (metrics.expandedHeight - metrics.retractedHeight) * p
            topR = 0.0
            botR = metrics.retractedBottomCornerRadius + (metrics.expandedBottomCornerRadius - metrics.retractedBottomCornerRadius) * p
        }

        let lockPanelVisible = evaluateLockPanelVisible(atMs: nowMs)
        let (glyphMounted, directOp, anc2Op) = evaluateGlyphHierarchy(atMs: nowMs)

        var fireUnlockSound = false
        if let soundMs = pendingUnlockSoundMs, !didFireUnlockSound, nowMs >= soundMs {
            didFireUnlockSound = true
            fireUnlockSound = true
        }

        let animating = isAnyTimelineActive(atMs: nowMs)
        var emitUnlockComplete = false

        if !animating {
            let hadUnlockRemoval = (glyphRemoveMs != nil)
            settledLockProgress = lockProgress
            lockPanelVisibleBaseline = lockPanelVisible
            glyphMountedBaseline = glyphMounted
            mode = .settled
            pendingLockPanelShowMs = nil
            pendingLockPanelHideMs = nil
            glyphMountStartMs = nil
            glyphUnlockFadeStartMs = nil
            glyphRemoveMs = nil
            pendingUnlockSoundMs = nil

            if hadUnlockRemoval && !didEmitUnlockCompletion {
                didEmitUnlockCompletion = true
                emitUnlockComplete = true
            }
        }

        return LockScreenAnimationFrame(
            timestampMs: nowMs,
            lockProgress: lockProgress,
            bodyWidth: bodyW,
            bodyHeight: bodyH,
            topShoulderRadius: topR,
            bottomCornerRadius: botR,
            lockPanelVisible: lockPanelVisible,
            glyphLayerMounted: glyphMounted,
            glyphDirectParentOpacity: directOp,
            glyphSecondAncestorOpacity: anc2Op,
            shouldPlayUnlockSound: fireUnlockSound,
            didCompleteUnlockSequence: emitUnlockComplete,
            isAnimating: animating
        )
    }

    private func evaluateLockProgress(atMs nowMs: Double) -> Double {
        switch mode {
        case .settled:
            return settledLockProgress
        case .horizontalLockUnlock(let baseLock, let lockGeoStart, let unlockGeoStart):
            var lockP = baseLock
            if let lStart = lockGeoStart {
                let delta = 1.0 - baseLock
                if nowMs >= lStart - AlcoveLockTiming.referenceFrameDurationMs {
                    let fLock = AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.lockRest, elapsedMs: nowMs - lStart)
                    lockP = baseLock + delta * fLock
                }
            }
            if let uStart = unlockGeoStart,
               nowMs >= uStart - AlcoveLockTiming.referenceFrameDurationMs {
                let fUnlock = AlcoveLockKeyframes.evaluate(AlcoveLockKeyframes.unlock, elapsedMs: nowMs - uStart)
                lockP -= fUnlock
            }
            return max(0.0, min(1.0, lockP))
        }
    }

    private func evaluateLockPanelVisible(atMs nowMs: Double) -> Bool {
        var visible = lockPanelVisibleBaseline
        if let showMs = pendingLockPanelShowMs, nowMs >= showMs {
            visible = true
        }
        if let hideMs = pendingLockPanelHideMs, nowMs >= hideMs {
            if let showMs = pendingLockPanelShowMs {
                if hideMs >= showMs {
                    visible = false
                }
            } else {
                visible = false
            }
        }
        return visible
    }

    private func evaluateGlyphHierarchy(atMs nowMs: Double) -> (mounted: Bool, directParentOp: Double, secondAncestorOp: Double) {
        var mounted = glyphMountedBaseline
        if let mountMs = glyphMountStartMs, nowMs >= mountMs {
            mounted = true
        }
        if let removeMs = glyphRemoveMs, nowMs >= removeMs {
            mounted = false
        }
        guard mounted else {
            return (false, 0.0, 0.0)
        }

        let directOp: Double
        if let mountMs = glyphMountStartMs {
            directOp = AlcoveLockKeyframes.evaluate(
                AlcoveLockKeyframes.glyphDirectParentFadeIn,
                elapsedMs: nowMs - mountMs,
                startValue: 0.0
            )
        } else {
            directOp = 1.0
        }

        var anc2Op: Double
        if let mountMs = glyphMountStartMs {
            anc2Op = AlcoveLockKeyframes.evaluate(
                AlcoveLockKeyframes.glyphSecondAncestorFadeIn,
                elapsedMs: nowMs - mountMs,
                startValue: 0.0
            )
        } else {
            anc2Op = 1.0
        }

        if let fadeOutStart = glyphUnlockFadeStartMs, nowMs >= fadeOutStart - AlcoveLockTiming.referenceFrameDurationMs {
            let fadeOutVal = AlcoveLockKeyframes.evaluate(
                AlcoveLockKeyframes.glyphSecondAncestorFadeOut,
                elapsedMs: nowMs - fadeOutStart,
                startValue: 1.0
            )
            anc2Op = min(anc2Op, fadeOutVal)
        }

        return (true, max(0.0, min(1.0, directOp)), max(0.0, min(1.0, anc2Op)))
    }

    private func isAnyTimelineActive(atMs nowMs: Double) -> Bool {
        if let showMs = pendingLockPanelShowMs, nowMs < showMs { return true }
        if let hideMs = pendingLockPanelHideMs, nowMs < hideMs { return true }
        if let mountMs = glyphMountStartMs, nowMs < mountMs + AlcoveLockTiming.lockGlyphDirectParentFadeInMs { return true }
        if let fadeOutStart = glyphUnlockFadeStartMs, nowMs < fadeOutStart + AlcoveLockTiming.unlockGlyphSecondAncestorFadeDurationMs { return true }
        if let removeMs = glyphRemoveMs, nowMs < removeMs { return true }
        if let soundMs = pendingUnlockSoundMs, !didFireUnlockSound, nowMs < soundMs { return true }

        switch mode {
        case .settled:
            return false
        case .horizontalLockUnlock(_, let lockStart, let unlockStart):
            if let lStart = lockStart, nowMs < lStart + AlcoveLockTiming.lockFromRestSettleMs {
                return true
            }
            if let uStart = unlockStart, nowMs < uStart + AlcoveLockTiming.unlockSettleMs {
                return true
            }
            return false
        }
    }
}
