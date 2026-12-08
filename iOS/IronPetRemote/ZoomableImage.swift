import SwiftUI
import UIKit

/// A picture that fits its container, zooms with a pinch, pans with a drag while zoomed and toggles between fit and 2.5x with a double tap.
/// The chat's attachment viewer and the file preview both show pictures with it.
struct ZoomableImage: View {
    let image: UIImage
    let label: String
    @State private var zoom: CGFloat = 1
    @State private var settledZoom: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var settledOffset = CGSize.zero

    var body: some View {
        Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
            .scaleEffect(zoom).offset(offset)
            .gesture(MagnifyGesture().onChanged { zoom = max(1, settledZoom * $0.magnification) }
                .onEnded { _ in settledZoom = zoom; if zoom == 1 { recenter() } })
            .simultaneousGesture(DragGesture().onChanged { if zoom > 1 { offset = CGSize(width: settledOffset.width + $0.translation.width, height: settledOffset.height + $0.translation.height) } }
                .onEnded { _ in settledOffset = offset },
                including: zoom > 1 ? .all : .subviews)
            .onTapGesture(count: 2) {
                withAnimation { zoom = zoom > 1 ? 1 : 2.5; settledZoom = zoom; if zoom == 1 { recenter() } }
            }
            .accessibilityLabel(label)
    }

    private func recenter() {
        offset = .zero
        settledOffset = .zero
    }
}
