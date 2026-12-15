// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenCAGlyphViews+Deterministic.swift (LockScreenIslandDriver-only)
//  RecognizeMe
//
//  Deterministic offscreen 60 fps verification rendering & analytical inspection helpers
//  compiled exclusively into `Tools/LockScreenIslandDriver` (`-DRECOGNIZEME_ISLAND_DRIVER`).
//  Kept out of the production `RecognizeMe.app` binary.
//

import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import SwiftUI

/// Optional deterministic trajectory override used by 60 fps offscreen verification renders.
nonisolated struct DeterministicAlcoveTrajectoryFrame: Equatable, Sendable {
    let containerProgress: CGFloat
    let directParentOpacity: Double
    let secondAncestorOpacity: Double
    let glyphLayerMounted: Bool

    init(
        containerProgress: CGFloat,
        directParentOpacity: Double,
        secondAncestorOpacity: Double = 1.0,
        glyphLayerMounted: Bool = true
    ) {
        self.containerProgress = containerProgress
        self.directParentOpacity = directParentOpacity
        self.secondAncestorOpacity = secondAncestorOpacity
        self.glyphLayerMounted = glyphLayerMounted
    }
}

/// Combined view for deterministic offscreen verification renders.
struct LockScreenIslandCompositeView: View {
    @ObservedObject var model: LockScreenIslandViewModel

    var body: some View {
        let panelSize = model.metrics.panelWindowFrame.size
        ZStack(alignment: .top) {
            LockScreenIslandBackdropView(model: model)
            LockScreenIslandForegroundView(model: model)
        }
        .frame(
            width: panelSize.width,
            height: panelSize.height,
            alignment: .top
        )
    }
}

nonisolated extension LAUIShakeAnimationBuilder {
    /// Analytical horizontal displacement `dx(t)` (pure horizontal, `dy == 0`) for deterministic
    /// offscreen rendering & automated trajectory verification.
    static func evaluateHorizontalOffset(at time: Double, boundsWidth: CGFloat) -> CGFloat {
        let amplitude = Double(boundsWidth * LAUIShakeParameters.amplitudeFactor)
        guard time >= 0 else { return 0 }

        let pushProgress: Double
        if time >= LAUIShakeParameters.pushDuration {
            pushProgress = 1.0
        } else {
            pushProgress = evalCubicBezierY(
                atX: time / LAUIShakeParameters.pushDuration,
                x1: 0.25, y1: 0.1, x2: 0.25, y2: 1.0
            )
        }
        let dxPush = amplitude * pushProgress

        let dxSpring: Double
        if time <= LAUIShakeParameters.springBeginTime {
            dxSpring = 0.0
        } else {
            let localT = (time - LAUIShakeParameters.springBeginTime) * Double(LAUIShakeParameters.springSpeed)
            let m = Double(LAUIShakeParameters.springMass)
            let k = Double(LAUIShakeParameters.springStiffness)
            let c = Double(LAUIShakeParameters.springDamping)
            let omega0 = sqrt(k / m)
            let zeta = c / (2.0 * sqrt(k * m))
            let omegaD = omega0 * sqrt(1.0 - zeta * zeta)
            let decay = exp(-zeta * omega0 * localT)
            let stepResponse = 1.0 - decay * (cos(omegaD * localT) + (zeta * omega0 / omegaD) * sin(omegaD * localT))
            dxSpring = -amplitude * stepResponse
        }

        let totalDur = LAUIShakeParameters.springBeginTime + analyticalSettlingDuration()
        if time >= totalDur {
            return 0.0
        }
        return CGFloat(dxPush + dxSpring)
    }

    static func beginTimeMode(of animation: CAAnimation) -> String? {
        let sel = NSSelectorFromString("beginTimeMode")
        guard animation.responds(to: sel) else { return nil }
        return animation.value(forKey: "beginTimeMode") as? String
    }

    private static func evalCubicBezierY(atX x: Double, x1: Double, y1: Double, x2: Double, y2: Double) -> Double {
        let targetX = max(0.0, min(1.0, x))
        var t = targetX
        for _ in 0..<8 {
            let u = 1.0 - t
            let bx = 3.0 * u * u * t * x1 + 3.0 * u * t * t * x2 + t * t * t
            let dbx = 3.0 * u * u * x1 + 6.0 * u * t * (x2 - x1) + 3.0 * t * t * (1.0 - x2)
            let err = bx - targetX
            if abs(err) < 1e-6 || abs(dbx) < 1e-6 { break }
            t = max(0.0, min(1.0, t - err / dbx))
        }
        let u = 1.0 - t
        return 3.0 * u * u * t * y1 + 3.0 * u * t * t * y2 + t * t * t
    }
}

@MainActor
extension BiometricGlyphStageNSView {
    /// Read-only inspection snapshot for automated verification of single-transition success & feature visibility.
    var debugLayerSummary: (featuresOpacity: Float, checkmarkOpacity: Float, checkmarkStrokeEnd: CGFloat, ring0Alpha: Float, ring1Alpha: Float) {
        (
            faceFeaturesContainer.opacity,
            checkmarkLayer.opacity,
            checkmarkLayer.strokeEnd,
            ring0QuadrantLayers.first?.opacity ?? 0,
            ring1QuadrantLayers.first?.opacity ?? 0
        )
    }

    var debugSlotOpacities: (faceOpacity: Float, touchOpacity: Float) {
        (faceSlotContainer.opacity, touchSlotContainer.opacity)
    }

    // MARK: - Deterministic Frame Evaluation (Offscreen 60 fps Verification)

    func renderDeterministic(
        mode: BiometricStageMode,
        time: TimeInterval,
        style: LAUIGlyphStyle,
        reduceBlur: Bool,
        externalAnimator: LAUIDualRingAnimator? = nil
    ) {
        rebuildFeaturePathsIfNeeded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAllAnimations()

        let hasExternal = (externalAnimator != nil)
        let detAnim = externalAnimator ?? LAUIDualRingAnimator(style: style, reduceBlur: reduceBlur)
        let tClamped = max(0.0, time)

        switch mode {
        case .hidden:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            faceSlotContainer.opacity = 0
            touchSlotContainer.opacity = 0

        case .idleBreathing:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.idle, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .authenticating:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.scanning, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .spinner:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.spinner, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .converging:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.converging, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .success:
            clearBlursAndTransforms()
            if !hasExternal {
                detAnim.setState(.matched, animated: false)
            }
            let dur = Self.checkmarkDrawDurationSeconds
            let u = max(0.0, min(1.0, tClamped / dur))
            let easeOut = 1.0 - pow(1.0 - u, 3.0)
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            checkmarkLayer.opacity = Float(min(1.0, tClamped / 0.04 + 0.15))
            checkmarkLayer.strokeEnd = CGFloat(max(0.04, easeOut))
            checkmarkLayer.strokeColor = detAnim.ring1.displayCGColor
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0

        case .failure:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.failed, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0
            let dx = LAUIShakeAnimationBuilder.evaluateHorizontalOffset(at: tClamped, boundsWidth: glyphDiameter)
            faceSlotContainer.transform = CATransform3DMakeTranslation(dx, 0, 0)

        case .carousel:
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.scanning, animated: false)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            applyTouchColor(detAnim.ring1.displayCGColor)
            let frame = BiometricCarouselTiming.evaluate(elapsedSeconds: tClamped)
            applyCarouselFrame(frame, allowCachedSnapshots: false)

        case .fingerprintOnly:
            clearBlursAndTransforms()
            hideCheckmarkImmediately()
            if !hasExternal {
                detAnim.setState(.idle, animated: false)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: true)
            applyTouchColor(detAnim.ring1.displayCGColor)
            faceSlotContainer.opacity = 0.0
            touchSlotContainer.opacity = 1.0

        case .finishing:
            clearBlursAndTransforms()
            if !hasExternal {
                detAnim.setState(.finishedSuccess, animated: false)
                detAnim.step(dtSeconds: tClamped)
            }
            renderCurrentRingFrame(overrideAnimator: detAnim, showFeatures: false)
            checkmarkLayer.opacity = 1.0
            checkmarkLayer.strokeEnd = 1.0
            checkmarkLayer.strokeColor = detAnim.ring1.displayCGColor
            faceSlotContainer.opacity = 1.0
            touchSlotContainer.opacity = 0
        }

        CATransaction.commit()
    }
}
