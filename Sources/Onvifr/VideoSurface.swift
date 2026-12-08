import AVFoundation
import SwiftUI

/// Показывает `AVSampleBufferDisplayLayer` плеера.
///
/// Слой создаётся в плеере (чтобы не терять кадры при перерисовке иерархии),
/// а UIViewRepresentable только встраивает его и держит размер.
struct VideoSurface: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> VideoSurfaceView {
        let view = VideoSurfaceView()
        view.attach(layer)
        return view
    }

    func updateNSView(_ nsView: VideoSurfaceView, context: Context) {
        nsView.attach(layer)
    }
}

final class VideoSurfaceView: NSView {
    private weak var attachedLayer: AVSampleBufferDisplayLayer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = CGColor(gray: 0.05, alpha: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) не используется")
    }

    override var isFlipped: Bool { true }

    func attach(_ displayLayer: AVSampleBufferDisplayLayer) {
        guard attachedLayer !== displayLayer else { return }
        attachedLayer?.removeFromSuperlayer()
        wantsLayer = true
        displayLayer.removeFromSuperlayer()
        layer?.addSublayer(displayLayer)
        displayLayer.frame = bounds
        attachedLayer = displayLayer
    }

    override func layout() {
        super.layout()
        // Без анимации: иначе при ресайзе окна видео «плывёт».
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        attachedLayer?.frame = bounds
        CATransaction.commit()
    }
}
