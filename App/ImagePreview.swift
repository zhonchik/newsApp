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

struct PhotoLayout: Equatable {
    let size: CGSize
    let maximumZoom: CGFloat

    init(image: CGSize, viewport: CGSize) {
        let fit = min(viewport.width / image.width, viewport.height / image.height)
        size = CGSize(width: image.width * fit, height: image.height * fit)
        maximumZoom = max(8, 1 / fit)
    }
}

// Leave motion and deceleration to the platform. A SwiftUI update with the same
// photo and viewport must not interrupt an active pinch or reset the scroll offset.
@MainActor private struct ZoomablePhoto {
    let bitmap: CGImage
    let alt: String
    let viewport: CGSize

    var layout: PhotoLayout? {
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        return PhotoLayout(image: CGSize(width: bitmap.width, height: bitmap.height), viewport: viewport)
    }

    var label: String { alt.isEmpty ? "Article image" : alt }
}

#if os(iOS)
extension ZoomablePhoto: UIViewRepresentable {
    func makeUIView(context: Context) -> PhotoScrollView {
        let scroll = PhotoScrollView()
        scroll.delegate = scroll
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.addSubview(scroll.photo)
        let tap = UITapGestureRecognizer(target: scroll, action: #selector(PhotoScrollView.toggleZoom(_:)))
        tap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(tap)
        return scroll
    }

    func updateUIView(_ scroll: PhotoScrollView, context: Context) {
        guard let layout else { return }
        scroll.photo.accessibilityLabel = label
        scroll.photo.isAccessibilityElement = true
        let changed = scroll.photo.image?.cgImage !== bitmap
        guard changed || scroll.viewport != viewport else { return }
        scroll.viewport = viewport
        scroll.zoomScale = 1
        scroll.maximumZoomScale = layout.maximumZoom
        if changed { scroll.photo.image = UIImage(cgImage: bitmap) }
        scroll.photo.frame = CGRect(origin: .zero, size: layout.size)
        scroll.contentSize = layout.size
        scroll.contentOffset = .zero
        scroll.setNeedsLayout()
    }
}

private final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
    let photo = UIImageView()
    var viewport = CGSize.zero

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                             y: max(bounds.height, contentSize.height) / 2)
        if photo.center != center { photo.center = center }
    }

    @objc func toggleZoom(_ tap: UITapGestureRecognizer) {
        if zoomScale > 1 {
            setZoomScale(1, animated: true)
        } else {
            let point = tap.location(in: photo)
            zoom(to: CGRect(x: point.x - bounds.width / 4, y: point.y - bounds.height / 4,
                            width: bounds.width / 2, height: bounds.height / 2), animated: true)
        }
    }
}
#else
extension ZoomablePhoto: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(frame: CGRect(origin: .zero, size: viewport))
        scroll.contentView = PhotoClipView(frame: scroll.bounds)
        scroll.drawsBackground = false
        scroll.allowsMagnification = true
        scroll.minMagnification = 1
        scroll.documentView = PreviewImageView()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let layout, let photo = scroll.documentView as? PreviewImageView else { return }
        photo.setAccessibilityLabel(label)
        let changed = photo.bitmap !== bitmap
        guard changed || photo.viewport != viewport else { return }
        photo.viewport = viewport
        scroll.magnification = 1
        scroll.maxMagnification = layout.maximumZoom
        if changed {
            photo.bitmap = bitmap
            photo.imageScaling = .scaleAxesIndependently
            photo.image = NSImage(cgImage: bitmap, size: .zero)
        }
        photo.setFrameSize(layout.size)
        scroll.contentView.scroll(to: .zero)
    }
}

final class PhotoClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let frame = documentView?.frame else { return rect }
        if rect.width > frame.width { rect.origin.x = frame.midX - rect.width / 2 }
        if rect.height > frame.height { rect.origin.y = frame.midY - rect.height / 2 }
        return rect
    }
}

private final class PreviewImageView: NSImageView {
    var bitmap: CGImage?
    var viewport = CGSize.zero
    private var lastPoint = CGPoint.zero

    override func mouseDown(with event: NSEvent) {
        lastPoint = event.locationInWindow
        guard event.clickCount == 2, let scroll = enclosingScrollView else { return }
        scroll.setMagnification(scroll.magnification > 1 ? 1 : 2, centeredAt: convert(lastPoint, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        let previous = clip.convert(lastPoint, from: nil)
        lastPoint = event.locationInWindow
        let point = clip.convert(lastPoint, from: nil)
        var rect = clip.bounds
        rect.origin.x += previous.x - point.x
        rect.origin.y += previous.y - point.y
        clip.scroll(to: clip.constrainBoundsRect(rect).origin)
        scroll.reflectScrolledClipView(clip)
    }
}
#endif
