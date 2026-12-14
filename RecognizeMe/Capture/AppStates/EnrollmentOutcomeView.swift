// SPDX-License-Identifier: GPL-3.0-only
//
//  EnrollmentOutcomeView.swift
//  RecognizeMe
//
//  Shared full-page enrollment outcome screen for completion, cardinal-pose timeout,
//  and camera/session failure states after the Notch Black Panel retracts.
//

import SwiftUI

struct EnrollmentOutcomeView: View {
    enum Icon {
        case restingFace
        case completedFace
        case cameraSymbol
    }

    struct Action: Identifiable {
        let id: Int
        let title: String
        let isProminent: Bool
        let handler: () -> Void
    }

    let icon: Icon
    let title: String
    let message: String
    var footnote: String? = nil
    var buttonSpacing: CGFloat = TutorialLayoutConstants.buttonsVerticalSpacing
    var buttonsTopPadding: CGFloat = TutorialLayoutConstants.buttonsTopPadding
    let actions: [Action]

    var body: some View {
        VStack(spacing: 0) {
            iconView
                .frame(maxWidth: .infinity)
                .frame(height: TutorialLayoutConstants.iconContainerHeight)
                .padding(.top, TutorialLayoutConstants.iconPaddingTop)
                .padding(.bottom, TutorialLayoutConstants.iconPaddingBottom)

            VStack(alignment: .center, spacing: 0) {
                Text(title)
                    .font(.system(size: TutorialLayoutConstants.titleFontSize, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .accessibilityAddTraits(.isHeader)

                Text(message)
                    .font(.system(size: TutorialLayoutConstants.messageFontSize, weight: .regular))
                    .foregroundStyle(Color(nsColor: .gray))
                    .padding(.top, 8)

                if let footnote {
                    Text(footnote)
                        .font(.system(size: 13.0, weight: .regular))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .padding(.top, 14)
                }
            }
            .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)

            Spacer(minLength: 0)

            VStack(alignment: .center, spacing: buttonSpacing) {
                ForEach(actions) { action in
                    FullWidthPillButton(
                        title: action.title,
                        isProminent: action.isProminent,
                        action: action.handler
                    )
                }
            }
            .padding(.top, buttonsTopPadding)
            .padding(.horizontal, TutorialLayoutConstants.standardHorizontalPadding)
            .padding(.bottom, TutorialLayoutConstants.splitLayoutBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var iconView: some View {
        switch icon {
        case .restingFace:
            FaceGlyphView(
                state: .welcomeResting,
                sizing: .tutorialContainer(height: TutorialLayoutConstants.iconContainerHeight)
            )
        case .completedFace:
            FaceGlyphView(
                state: FaceGlyphState(
                    highlightedCardinals: Set(FaceGlyphCardinal.allCases),
                    showsOuterGuides: true
                ),
                sizing: .tutorialContainer(height: TutorialLayoutConstants.iconContainerHeight),
                tintColor: CapturePalette.adaptiveSuccessGreen
            )
        case .cameraSymbol:
            Image(systemName: "camera.fill")
                .font(.system(size: 72, weight: .regular))
                .foregroundStyle(Color(nsColor: .labelColor))
                .accessibilityHidden(true)
        }
    }
}
