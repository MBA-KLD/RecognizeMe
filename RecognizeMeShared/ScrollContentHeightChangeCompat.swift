import SwiftUI

private struct ScrollContentHeightChangeCompat: ViewModifier {
    let onChange: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height
            } action: { _, height in
                onChange(height)
            }
        } else {
            content.background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { onChange(geometry.size.height) }
                        .onChange(of: geometry.size.height) { onChange($0) }
                }
            }
        }
    }
}

extension View {
    func onScrollContentHeightChange(perform action: @escaping (CGFloat) -> Void) -> some View {
        modifier(ScrollContentHeightChangeCompat(onChange: action))
    }

    func onGeometrySizeChange(perform action: @escaping (CGSize) -> Void) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { action(geometry.size) }
                    .onChange(of: geometry.size) { action($0) }
            }
        }
    }
}