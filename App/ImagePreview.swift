import SwiftUI

struct ImagePreviewRequest {
    let url: URL
    let width: Int
    let alt: String
}

struct ImagePreview: View {
    let request: ImagePreviewRequest
    let close: () -> Void
    @State private var bitmap: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let bitmap {
                GeometryReader { geometry in
                    ZoomablePhoto(bitmap: bitmap, alt: request.alt, viewport: geometry.size)
                }
            } else if failed {
                Label("Image unavailable", systemImage: "photo")
            } else {
                ProgressView().tint(.white)
            }
        }
        .foregroundStyle(.white)
        .overlay(alignment: .topTrailing) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .foregroundStyle(.white).background(.black.opacity(0.65), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close image preview")
            .keyboardShortcut(.cancelAction)
            .padding(12)
        }
        .accessibilityAction(.escape) { close() }
        .task {
            let image = await MediaCache.shared.previewImage(for: request.url, displayWidth: request.width)
            guard !Task.isCancelled else { return }
            bitmap = image
            failed = image == nil
        }
    }
}

struct PhotoTransform: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    func applying(magnification: CGFloat = 1, anchor: UnitPoint = .center, drag: CGSize = .zero,
                  image: CGSize, viewport: CGSize) -> Self {
        let fit = min(viewport.width / image.width, viewport.height / image.height)
        let zoom = min(max(1, magnification * scale), max(8, 1 / fit))
        let ratio = zoom / scale
        func position(_ previous: CGFloat, _ delta: CGFloat, _ origin: CGFloat,
                      _ length: CGFloat, _ pixels: CGFloat) -> CGFloat {
            let bound = max(0, (pixels * fit * zoom - length) / 2)
            let value = previous * ratio + (origin - 0.5) * length * (1 - ratio) + delta
            return min(bound, max(-bound, value))
        }
        return Self(scale: zoom, offset: CGSize(
            width: position(offset.width, drag.width, anchor.x, viewport.width, image.width),
            height: position(offset.height, drag.height, anchor.y, viewport.height, image.height)))
    }
}

private struct ZoomablePhoto: View {
    let bitmap: CGImage
    let alt: String
    let viewport: CGSize
    @State private var transform = PhotoTransform()
    @GestureState private var live: PhotoTransform?

    var body: some View {
        let current = live ?? transform
        let pixels = CGSize(width: bitmap.width, height: bitmap.height)
        let pinch = MagnifyGesture().map { value in
            transform.applying(magnification: value.magnification, anchor: value.startAnchor,
                               image: pixels, viewport: viewport)
        }
        let pan = DragGesture().map { value in
            transform.applying(drag: value.translation, image: pixels, viewport: viewport)
        }
        Image(bitmap, scale: 1, label: Text(alt.isEmpty ? "Article image" : alt))
            .resizable().scaledToFit()
            .frame(width: viewport.width, height: viewport.height)
            .scaleEffect(current.scale)
            .offset(current.offset)
            .frame(width: viewport.width, height: viewport.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(pinch.exclusively(before: pan).map { value in
                switch value {
                case .first(let result), .second(let result): return result
                }
            }
            .updating($live) { value, state, _ in state = value }
            .onEnded { transform = $0 })
            .onChange(of: viewport) { transform = PhotoTransform() }
            .onTapGesture(count: 2) {
                transform = transform.scale > 1 ? PhotoTransform()
                    : transform.applying(magnification: 2, image: pixels, viewport: viewport)
            }
    }
}
