// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenIslandViews.swift
//  RecognizeMe
//
//  Dual-layer SwiftUI presentation views for the Lock-Screen Notch Island:
//    - `LockScreenIslandBackdropView` (`CGShieldingWindowLevel()` = 2147483628):
//      Pure opaque `#000000` `AlcoveIslandShape` (continuous bottom corners + concave top shoulders,
//      zero stroke/outline, ZERO in-layer `.shadow(...)` animation — visual shadow is provided by
//      standard WindowServer window shadow on the primary `NSPanel` per Report 67 §2 & 2026-12-02 brief).
//      Driven frame-by-frame by `LockScreenAnimationEngine` (zero SwiftUI implicit double-animation).
//    - `LockScreenIslandForegroundView` (`CGShieldingWindowLevel() + 1` = 2147483629):
//      Preserves RecognizeMe's left-lock + right-biometric layout (`10x14` lock glyph bounds inside `16x16`
//      direct parent slot + right `BiometricGlyphCAStageView`), hosted inside Alcove's exact two-level
//      ancestor opacity hierarchy:
//        * Mounts on the exact lock geometry start frame (+313 ms rest / +298 ms expanded).
//        * Direct parent opacity fades 0->1 over ~600 ms on lock; stays 1.0 on unlock (never fades out).
//        * 2nd ancestor opacity fades 0->1 over ~500 ms on lock; fades 1->0 starting +25 ms after unlock
//          geometry onset (+590 ms: 0.94 -> 0.22 -> 0.00).
//        * Layer is removed (not faded) at unlock settle + 266 ms.
//    - `LockScreenIslandCompositeView`: combined view for deterministic offscreen verification renders.
//

import CoreGraphics
import Combine
import SwiftUI

// MARK: - Presentation State & Container Morphology

nonisolated enum LockScreenIslandState: String, CaseIterable, Equatable, Hashable, Sendable {
    /// Completely hidden / collapsed (unlocked desktop or pre-lock).
    case hidden
    /// Lock screen standby (view state 0 -> t=0, radius `0.5210`, rings stationary).
    case idle
    /// Actively scanning face (view state 1 / Reticles -> t=1, radius `0.9436`, rings STRICTLY stationary).
    case authenticating
    /// Post-match authorization processing (view state 2 / Spinner -> t=3 dual-ring 3D or t=4 coplanar).
    case spinner
    /// Transition / convergence (view state 5 -> t=4 `coplanar<false>`, Z-axis `1000 ms`).
    case converging
    /// Match succeeded (view state 3 -> t=5, immediate ring stop + checkmark + unlock choreography).
    case success
    /// Match failed (view state 4 -> t=0, immediate ring stop + right-wing Duo A5 shake; pill container unchanged).
    case failure
    /// Post-failure dual-biometric carousel: 5.50 s Face <-> Fingerprint loop (pill container unchanged).
    case carousel
    /// Finishing / tail state (view state 6/7 -> t=5/6; runs one-shot `coplanar<true>` <=1000 ms if exiting coplanar).
    case finishing
    /// Max failures / timeout / unavailable Face ID while still locked: keeps 253x32 lock pill with left padlock and right fingerprint only.
    case yielded
}

/// Container silhouette target driven by `LockScreenAnimationEngine`.
nonisolated enum LockScreenContainerMorphState: String, Equatable, Hashable, Sendable {
    /// Exact system notch silhouette (`179 x 32`, top shoulder `7.643 pt/side`, bottom curvature `20.85 pt`).
    case collapsed
    /// Active lock-screen pill (`253 x 32`, top shoulder `12.229 pt/side`, bottom curvature `23.98 pt`).
    case lockPill
}

/// Observable presentation model driving both primary & companion panels in frame-exact lockstep.
@MainActor
final class LockScreenIslandViewModel: ObservableObject {
    @Published var state: LockScreenIslandState = .hidden
    @Published var metrics: LockScreenIslandMetrics = .referenceNotchedMacBook

    /// Current target container state (`collapsed`, `lockPill`, or `expanded`).
    @Published var containerMorphState: LockScreenContainerMorphState = .collapsed

    // MARK: - Frame-Exact Live Geometry & Two-Level Opacity (Driven by `LockScreenAnimationEngine`)

    /// Live rendered silhouette dimensions (single-driven by `LockScreenAnimationEngine`; zero SwiftUI double-animation).
    @Published var liveBodyWidth: CGFloat = 179.0
    @Published var liveBodyHeight: CGFloat = 32.0
    @Published var liveTopShoulderRadius: CGFloat = 5.0
    @Published var liveBottomCornerRadius: CGFloat = 10.0

    /// Instantaneous LockPanel visibility flag (+60/+25 ms lock, +199 ms unlock).
    @Published var lockPanelVisible: Bool = false

    /// Lock + biometric glyph layer mount state (mounts on lock geometry start; removed without fading at settle + 266 ms).
    @Published var glyphLayerMounted: Bool = false
    /// Direct parent opacity (~600 ms fade-in on lock; stays 1.0 on unlock).
    @Published var glyphDirectParentOpacity: Double = 0.0
    /// 2nd ancestor opacity (~500 ms fade-in on lock; fades out starting +25 ms after unlock geometry onset).
    @Published var glyphSecondAncestorOpacity: Double = 0.0

    /// `true` once macOS has unlocked and the island is opening its padlock & retracting into the Notch.
    @Published var isUnlocking: Bool = false

    /// Incremented each time a right-wing biometric failure shake should fire.
    @Published var shakeNonce: UInt64 = 0
    /// Selected glyph style (`0...9`; defaults to `style = 0` -> `speed0` + 4-stop color band).
    @Published var glyphStyle: LAUIGlyphStyle = .recognizeMeDefault
    /// Optional subtle diagnostic tag (e.g., `"SPACE=400"`, `nil` in production).
    @Published var diagnosticBadgeText: String? = nil
    @Published var vaultUnavailable = false
    #if RECOGNIZEME_ISLAND_DRIVER
    @Published var reduceBlurOverride: Bool? = nil
    @Published var deterministicTime: TimeInterval? = nil
    @Published var deterministicAnimator: LAUIDualRingAnimator? = nil
    @Published var deterministicFrame: LockScreenAnimationFrame? = nil
    @Published var deterministicTrajectory: DeterministicAlcoveTrajectoryFrame? = nil
    #endif

    // MARK: - Derived Properties

    var isRetracted: Bool {
        state == .hidden
    }

    var isLockUnlocked: Bool {
        state == .success || state == .finishing || isUnlocking
    }

    var biometricStageMode: BiometricStageMode {
        switch state {
        case .hidden: return .hidden
        case .idle: return .idleBreathing
        case .authenticating: return .authenticating
        case .spinner: return .spinner
        case .converging: return .converging
        case .success: return .success
        case .failure: return .failure
        case .carousel: return .carousel
        case .finishing: return .finishing
        case .yielded: return .fingerprintOnly
        }
    }

    #if RECOGNIZEME_ISLAND_DRIVER
    var resolvedBodyWidth: CGFloat {
        if let frame = deterministicFrame { return frame.bodyWidth }
        if let traj = deterministicTrajectory {
            let p = max(0.0, min(1.0, traj.containerProgress))
            return metrics.retractedBodyWidth + (metrics.expandedBodyWidth - metrics.retractedBodyWidth) * p
        }
        if deterministicTime != nil {
            return isRetracted ? metrics.retractedBodyWidth : metrics.expandedBodyWidth
        }
        return liveBodyWidth
    }

    var resolvedBodyHeight: CGFloat {
        if let frame = deterministicFrame { return frame.bodyHeight }
        if let traj = deterministicTrajectory {
            if metrics.anchorMode == .physicalNotch { return metrics.expandedHeight }
            let p = max(0.0, min(1.0, traj.containerProgress))
            return metrics.retractedHeight + (metrics.expandedHeight - metrics.retractedHeight) * p
        }
        if deterministicTime != nil {
            if metrics.anchorMode == .physicalNotch { return metrics.expandedHeight }
            return isRetracted ? metrics.retractedHeight : metrics.expandedHeight
        }
        return liveBodyHeight
    }

    var resolvedTopShoulderRadius: CGFloat {
        if let frame = deterministicFrame { return frame.topShoulderRadius }
        if let traj = deterministicTrajectory {
            let p = max(0.0, min(1.0, traj.containerProgress))
            return metrics.retractedEarRadius + (metrics.expandedEarRadius - metrics.retractedEarRadius) * p
        }
        if deterministicTime != nil {
            return isRetracted ? metrics.retractedEarRadius : metrics.expandedEarRadius
        }
        return liveTopShoulderRadius
    }

    var resolvedBottomCornerRadius: CGFloat {
        if let frame = deterministicFrame { return frame.bottomCornerRadius }
        if let traj = deterministicTrajectory {
            let p = max(0.0, min(1.0, traj.containerProgress))
            return metrics.retractedBottomCornerRadius + (metrics.expandedBottomCornerRadius - metrics.retractedBottomCornerRadius) * p
        }
        if deterministicTime != nil {
            return isRetracted ? metrics.retractedBottomCornerRadius : metrics.expandedBottomCornerRadius
        }
        return liveBottomCornerRadius
    }

    var resolvedGlyphLayerMounted: Bool {
        if let frame = deterministicFrame { return frame.glyphLayerMounted }
        if let traj = deterministicTrajectory { return traj.glyphLayerMounted }
        if deterministicTime != nil { return !isRetracted }
        return glyphLayerMounted
    }

    var resolvedGlyphDirectParentOpacity: Double {
        if let frame = deterministicFrame { return frame.glyphDirectParentOpacity }
        if let traj = deterministicTrajectory { return max(0.0, min(1.0, traj.directParentOpacity)) }
        if deterministicTime != nil { return isRetracted ? 0.0 : 1.0 }
        return glyphDirectParentOpacity
    }

    var resolvedGlyphSecondAncestorOpacity: Double {
        if let frame = deterministicFrame { return frame.glyphSecondAncestorOpacity }
        if let traj = deterministicTrajectory { return max(0.0, min(1.0, traj.secondAncestorOpacity)) }
        if deterministicTime != nil { return isRetracted ? 0.0 : 1.0 }
        return glyphSecondAncestorOpacity
    }
    #else
    var resolvedBodyWidth: CGFloat { liveBodyWidth }
    var resolvedBodyHeight: CGFloat { liveBodyHeight }
    var resolvedTopShoulderRadius: CGFloat { liveTopShoulderRadius }
    var resolvedBottomCornerRadius: CGFloat { liveBottomCornerRadius }
    var resolvedGlyphLayerMounted: Bool { glyphLayerMounted }
    var resolvedGlyphDirectParentOpacity: Double { glyphDirectParentOpacity }
    var resolvedGlyphSecondAncestorOpacity: Double { glyphSecondAncestorOpacity }
    #endif

    /// Applies an evaluated `LockScreenAnimationFrame` to the observable presentation model with minimal invalidations.
    func applyAnimationFrame(_ frame: LockScreenAnimationFrame) {
        if abs(liveBodyWidth - frame.bodyWidth) > 1e-4 { liveBodyWidth = frame.bodyWidth }
        if abs(liveBodyHeight - frame.bodyHeight) > 1e-4 { liveBodyHeight = frame.bodyHeight }
        if abs(liveTopShoulderRadius - frame.topShoulderRadius) > 1e-4 { liveTopShoulderRadius = frame.topShoulderRadius }
        if abs(liveBottomCornerRadius - frame.bottomCornerRadius) > 1e-4 { liveBottomCornerRadius = frame.bottomCornerRadius }
        if lockPanelVisible != frame.lockPanelVisible { lockPanelVisible = frame.lockPanelVisible }
        if glyphLayerMounted != frame.glyphLayerMounted { glyphLayerMounted = frame.glyphLayerMounted }
        if abs(glyphDirectParentOpacity - frame.glyphDirectParentOpacity) > 1e-4 {
            glyphDirectParentOpacity = frame.glyphDirectParentOpacity
        }
        if abs(glyphSecondAncestorOpacity - frame.glyphSecondAncestorOpacity) > 1e-4 {
            glyphSecondAncestorOpacity = frame.glyphSecondAncestorOpacity
        }

        let targetMorph: LockScreenContainerMorphState = frame.lockProgress > 0.05 ? .lockPill : .collapsed
        if containerMorphState != targetMorph {
            containerMorphState = targetMorph
        }
    }

    /// Directly snaps both container and content state to resting `179 x 32` without animation.
    func snapToCollapsed() {
        containerMorphState = .collapsed
        liveBodyWidth = metrics.retractedBodyWidth
        liveBodyHeight = metrics.retractedHeight
        liveTopShoulderRadius = metrics.retractedEarRadius
        liveBottomCornerRadius = metrics.retractedBottomCornerRadius
        lockPanelVisible = false
        glyphLayerMounted = false
        glyphDirectParentOpacity = 0.0
        glyphSecondAncestorOpacity = 0.0
        isUnlocking = false
    }

    /// Directly snaps to locked terminal state `253 x 32` with full opacity glyphs (used on wake while locked).
    func snapToLockPill() {
        containerMorphState = .lockPill
        liveBodyWidth = metrics.expandedBodyWidth
        liveBodyHeight = metrics.expandedHeight
        liveTopShoulderRadius = metrics.expandedEarRadius
        liveBottomCornerRadius = metrics.expandedBottomCornerRadius
        lockPanelVisible = true
        glyphLayerMounted = true
        glyphDirectParentOpacity = 1.0
        glyphSecondAncestorOpacity = 1.0
        isUnlocking = false
    }
}

// MARK: - Primary Panel View (Backdrop Silhouette @ `CGShieldingWindowLevel()`)

struct LockScreenIslandBackdropView: View {
    @ObservedObject var model: LockScreenIslandViewModel

    var body: some View {
        let m = model.metrics
        let panelSize = m.panelWindowFrame.size
        let bodyW = model.resolvedBodyWidth
        let bodyH = model.resolvedBodyHeight
        let topR = model.resolvedTopShoulderRadius
        let botR = model.resolvedBottomCornerRadius

        // Pure opaque #000000 silhouette with ZERO in-layer `.shadow(...)` animation:
        // visual shadow is produced exclusively by WindowServer standard window shadow (`primaryPanel.hasShadow = true`).
        ZStack(alignment: .top) {
            if m.anchorMode == .physicalNotch {
                AlcoveIslandShape(
                    bodyWidth: bodyW,
                    height: bodyH,
                    topShoulderRadius: topR,
                    bottomCornerRadius: botR
                )
                .fill(Color.black)
            } else {
                // External non-notch floating pill fallback.
                let retracted = (bodyW <= m.retractedBodyWidth + 0.5 && !model.resolvedGlyphLayerMounted)
                Capsule(style: .continuous)
                    .fill(Color.black)
                    .frame(width: bodyW, height: bodyH)
                    .padding(.top, m.topEdgeInset)
                    .opacity(retracted ? 0.0 : 1.0)
            }
        }
        .frame(
            width: panelSize.width,
            height: panelSize.height,
            alignment: .top
        )
    }
}

// MARK: - Companion Panel View (Foreground Glyphs @ `CGShieldingWindowLevel() + 1`)

struct LockScreenIslandForegroundView: View {
    @ObservedObject var model: LockScreenIslandViewModel

    var body: some View {
        let m = model.metrics
        let panelSize = m.panelWindowFrame.size
        #if RECOGNIZEME_ISLAND_DRIVER
        let isDeterministic = (model.deterministicTime != nil || model.deterministicTrajectory != nil || model.deterministicFrame != nil)
        #else
        let isDeterministic = false
        #endif
        let pillBodyW = m.expandedBodyWidth
        let bodyW = model.resolvedBodyWidth
        let islandH = m.expandedHeight
        // Track the pill's outer edges as it expands/retracts between rest (`179`) and lock (`253`) so both
        // wings glide smoothly inside the moving black pill (`锁字随药丸回缩`) and never float outside in mid-air.
        // At settled `253x32` (`bodyW >= pillBodyW`), `wingShift == 0` -> zero offset, unclipped Duo A5 shake.
        let maxWingShift = m.anchorMode == .physicalNotch ? m.expandedWingWidth : max(0.0, (pillBodyW - m.retractedBodyWidth) * 0.5)
        let wingShift = max(0.0, min(maxWingShift, (pillBodyW - bodyW) * 0.5))

        ZStack(alignment: .top) {
            if model.vaultUnavailable && model.state == .yielded && !model.isUnlocking {
                Text(L10n.string("pane.face.vaultUnavailable"))
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.top, m.topEdgeInset + islandH + 4)
            }

            // 2. Lock + Biometric glyph layer tree:
            //    - Mounts on the exact lock geometry start frame (+313 ms rest / +298 ms expanded).
            //    - Direct parent layer (`compositingGroup` + `glyphDirectParentOpacity`):
            //      fades 0->1 over ~600 ms on lock-in; NEVER fades out on unlock (stays 1.0).
            //    - 2nd ancestor layer (`compositingGroup` + `glyphSecondAncestorOpacity`):
            //      fades 0->1 over ~500 ms on lock-in; fades 1->0 starting +25 ms after unlock geometry onset.
            //    - Removed cleanly from the view/layer tree (not faded) at unlock settle + 266 ms.
            if model.resolvedGlyphLayerMounted {
                // Direct parent container (Anc1)
                HStack(spacing: 0) {
                    // Left wing (`37.0 pt` on 1470x956@2x): `10 x 14` runtime lock glyph bounds inside `16 x 16` slot.
                    HStack(spacing: 0) {
                        Spacer().frame(width: m.lockLeftInset)
                        AlcoveLockSymbolView(
                            isUnlocked: model.isLockUnlocked,
                            animated: !isDeterministic,
                            glyphBounds: m.lockGlyphBounds
                        )
                        .frame(width: m.lockIconSize.width, height: m.lockIconSize.height, alignment: .leading)
                        Spacer(minLength: 0)
                    }
                    .frame(width: m.expandedWingWidth, height: islandH, alignment: .leading)
                    .offset(x: wingShift)

                    // Center physical notch cutout (`179 pt` on 1470x956@2x; strictly unobstructed).
                    ZStack {
                        if let badge = model.diagnosticBadgeText, !badge.isEmpty {
                            Text(badge)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.yellow)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.black.opacity(0.75), in: Capsule())
                                .offset(y: m.anchorMode == .physicalNotch ? (islandH * 0.5 + 10) : 0)
                        }
                    }
                    .frame(width: m.centerCutoutWidth, height: islandH)

                    // Right wing (`37.0 pt` on 1470x956@2x): FaceID / TouchID / Completion `.ca` stage.
                    // Preserves RecognizeMe's layout, optical alignment, Duo A5 shake, and 5.5 s carousel.
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Group {
                            if model.vaultUnavailable && model.state == .yielded {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityLabel(L10n.string("pane.face.vaultUnavailable"))
                            } else {
                                #if RECOGNIZEME_ISLAND_DRIVER
                                BiometricGlyphCAStageView(
                                    mode: model.biometricStageMode,
                                    shakeNonce: model.shakeNonce,
                                    glyphDiameter: m.biometricGlyphSize,
                                    glyphStyle: model.glyphStyle,
                                    reduceBlurOverride: model.reduceBlurOverride,
                                    deterministicTime: model.deterministicTime,
                                    deterministicAnimator: model.deterministicAnimator
                                )
                                .equatable()
                                #else
                                BiometricGlyphCAStageView(
                                    mode: model.biometricStageMode,
                                    shakeNonce: model.shakeNonce,
                                    glyphDiameter: m.biometricGlyphSize,
                                    glyphStyle: model.glyphStyle
                                )
                                .equatable()
                                #endif
                            }
                        }
                        .frame(width: m.biometricGlyphSize, height: m.biometricGlyphSize)
                        Spacer().frame(width: m.biometricRightInset)
                    }
                    .frame(width: m.expandedWingWidth, height: islandH, alignment: .trailing)
                    .offset(x: -wingShift)
                }
                .frame(width: pillBodyW, height: islandH, alignment: .center)
                .padding(.top, m.topEdgeInset)
                .compositingGroup()
                .opacity(model.resolvedGlyphDirectParentOpacity * model.resolvedGlyphSecondAncestorOpacity)
            }
        }
        .frame(
            width: panelSize.width,
            height: panelSize.height,
            alignment: .top
        )
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - SF Symbol Padlock View (`lock.fill` / `lock.open.fill`)

/// Pure white native macOS SF Symbol padlock sized to match Report 67 §9 runtime bounds (`10 x 14 pt`),
/// hosted unclipped inside the `16 x 16 pt` direct parent slot so `lock.open.fill` shackle stays crisp.
struct AlcoveLockSymbolView: View {
    var isUnlocked: Bool
    var animated: Bool = true
    var glyphBounds: CGSize = CGSize(width: 10.0, height: 14.0)

    private var lockImage: some View {
        Image(systemName: isUnlocked ? "lock.open.fill" : "lock.fill")
            .font(.system(size: glyphBounds.height, weight: .medium))
            .imageScale(.medium)
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(Color.white)
            .frame(minWidth: glyphBounds.width, minHeight: glyphBounds.height, alignment: .center)
    }

    var body: some View {
        if #available(macOS 14, *) {
            lockImage.contentTransition(animated ? .symbolEffect(.replace.upUp.byLayer) : .identity)
        } else {
            lockImage
        }
    }
}
