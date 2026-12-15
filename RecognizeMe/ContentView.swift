// SPDX-License-Identifier: GPL-3.0-only
//
//  ContentView.swift
//  RecognizeMe
//
//  Root App window host managing all enrollment presentation states:
//    - `.tutorial(.welcome / .howToSetUp)`: Page 1 tutorial (zero camera startup)
//    - `.capturing`: App window shows Waiting State until camera setup completes and the Notch panel opens
//    - `.completed`: Wake-up completion state after Notch checkmark & retract
//    - `.cardinalTimeout`: 60.0 s timeout full-page recovery (Try Again / Fewer Angles / Cancel)
//    - `.failed`: Failure full-page recovery (Try Again / Cancel)
//

import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var coordinator: CaptureCoordinator

    init(coordinator: CaptureCoordinator) {
        self.coordinator = coordinator
    }

    /// Convenience initializer for SwiftUI previews and standalone usage.
    init(initialPage: TutorialPage? = nil) {
        let resolvedPage: TutorialPage
        if let initialPage {
            resolvedPage = initialPage
        } else {
            #if DEBUG
            if let envPage = ProcessInfo.processInfo.environment["RECOGNIZEME_PAGE"],
               let parsed = TutorialPage(rawValue: envPage) {
                resolvedPage = parsed
            } else {
                resolvedPage = .welcome
            }
            #else
            resolvedPage = .welcome
            #endif
        }
        let resolvedLang = ContentView.resolveEnvironmentLanguage()
        self.coordinator = CaptureCoordinator(
            initialStep: .tutorial(resolvedPage),
            language: resolvedLang
        )
    }

    static func resolveEnvironmentLanguage() -> AppLocaleOverride? {
        L10n.environmentLocaleOverride
    }

    static func resolveInitialTutorialPage() -> TutorialPage {
        #if DEBUG
        if let envPage = ProcessInfo.processInfo.environment["RECOGNIZEME_PAGE"],
           let parsed = TutorialPage(rawValue: envPage) {
            return parsed
        }
        #endif
        return .welcome
    }

    private var tutorialPageBinding: Binding<TutorialPage> {
        Binding(
            get: {
                if case .tutorial(let page) = coordinator.step {
                    return page
                }
                return .welcome
            },
            set: { newPage in
                coordinator.step = .tutorial(newPage)
            }
        )
    }

    var body: some View {
        ZStack {
            switch coordinator.step {
            case .tutorial:
                TutorialView(
                    page: tutorialPageBinding,
                    layoutWidth: .standard,
                    language: coordinator.language,
                    isAlternateFace: coordinator.enrollmentTarget.isAlternate,
                    onCompleteWelcome: {},
                    onCompleteTutorial: {
                        coordinator.startCapture()
                    },
                    onCancel: {
                        let win = coordinator.hostAppWindow ?? NSApplication.shared.keyWindow
                        coordinator.shutdown()
                        win?.close()
                    }
                )
                .transition(.opacity)

            case .confirmingExternalCamera:
                ExternalCameraConfirmationView(
                    identity: coordinator.externalCameraIdentity,
                    language: coordinator.language,
                    onUseCamera: coordinator.approveExternalCameraUse,
                    onCancel: coordinator.rejectExternalCameraUse
                )
                .transition(.opacity)

            case .capturing:
                AppWaitingView(
                    language: coordinator.language,
                    canCancel: coordinator.phase != .saved && !coordinator.isCancellingCapture,
                    onCancel: {
                        coordinator.cancelCapture(source: "waiting_cancel_button")
                    }
                )
                .transition(.opacity)

            case .completed(let usedFewerAngles):
                EnrollmentOutcomeView(
                    icon: .completedFace,
                    title: CaptureStrings.completedTitle(language: coordinator.language, isAlternate: coordinator.enrollmentTarget.isAlternate),
                    message: CaptureStrings.completedMessage(
                        usedFewerAngles: usedFewerAngles,
                        language: coordinator.language,
                        isAlternate: coordinator.enrollmentTarget.isAlternate
                    ),
                    actions: [
                        .init(id: 0, title: CaptureStrings.doneButtonTitle(language: coordinator.language), isProminent: true) {
                            let win = coordinator.hostAppWindow ?? NSApplication.shared.keyWindow
                            coordinator.shutdown()
                            win?.close()
                        },
                        .init(id: 1, title: CaptureStrings.setUpAgainButtonTitle(language: coordinator.language), isProminent: false) {
                            coordinator.setUpAgainForCurrentRole()
                        },
                    ]
                )
                .transition(.opacity)

            case .cardinalTimeout:
                EnrollmentOutcomeView(
                    icon: .restingFace,
                    title: CaptureStrings.timeoutTitle(language: coordinator.language),
                    message: CaptureStrings.cardinalTimeoutMessage(language: coordinator.language),
                    buttonSpacing: 12,
                    buttonsTopPadding: 20,
                    actions: [
                        .init(id: 0, title: CaptureStrings.tryAgainButtonTitle(language: coordinator.language), isProminent: true) {
                            coordinator.startCapture()
                        },
                        .init(id: 1, title: CaptureStrings.continueWithFewerAnglesButtonTitle(language: coordinator.language), isProminent: false) {
                            coordinator.continueWithFewerAngles()
                        },
                        .init(id: 2, title: CaptureStrings.cancelButtonTitle(language: coordinator.language), isProminent: false) {
                            coordinator.returnToTutorial(.welcome)
                        },
                    ]
                )
                .transition(.opacity)

            case .failed(let reason):
                EnrollmentOutcomeView(
                    icon: reason == .noCameraDetected ? .cameraSymbol : .restingFace,
                    title: CaptureStrings.failureTitle(reason: reason, language: coordinator.language),
                    message: CaptureStrings.failureMessage(reason: reason, language: coordinator.language),
                    footnote: reason == .cameraPermissionDenied ? CaptureStrings.cameraPermissionHint(language: coordinator.language) : nil,
                    actions: [
                        .init(id: 0, title: CaptureStrings.tryAgainButtonTitle(language: coordinator.language), isProminent: true) {
                            coordinator.startCapture()
                        },
                        .init(id: 1, title: CaptureStrings.cancelButtonTitle(language: coordinator.language), isProminent: false) {
                            coordinator.returnToTutorial(.welcome)
                        },
                    ]
                )
                .transition(.opacity)
            }
        }
        .frame(
            width: TutorialLayoutConstants.macWindowWidth,
            height: TutorialLayoutConstants.macWindowHeight
        )
        .animation(.easeInOut(duration: 0.28), value: coordinator.step)
        .background(
            HostWindowAccessor { window in
                coordinator.attachHostWindow(window)
            }
        )
        .onDisappear {
            coordinator.shutdown()
        }
    }
}

/// Captures the hosting `NSWindow` so `CaptureCoordinator` anchors the Notch Black Panel to the exact active display.
private struct HostWindowAccessor: NSViewRepresentable {
    let onWindowAttached: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowObservingNSView()
        view.onWindowAttached = onWindowAttached
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let v = nsView as? WindowObservingNSView {
            v.onWindowAttached = onWindowAttached
            v.notifyWindowIfChanged()
        }
    }
}

private final class WindowObservingNSView: NSView {
    var onWindowAttached: ((NSWindow?) -> Void)?
    private weak var lastReportedWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        notifyWindowIfChanged()
    }

    func notifyWindowIfChanged() {
        guard window !== lastReportedWindow else { return }
        lastReportedWindow = window
        onWindowAttached?(window)
    }
}

#Preview("Light") {
    ContentView()
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    ContentView()
        .preferredColorScheme(.dark)
}
