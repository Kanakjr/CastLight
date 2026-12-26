import MetalKit
import SwiftUI

/// The picture. Taps show or hide the controls; a double tap or a pinch switches between the whole picture and filling
/// the screen, as in the iPad's own video player.
struct PadMetalView: UIViewRepresentable {
    let renderer: MetalVideoRenderer
    var onTap: () -> Void
    var onZoom: (Bool?) -> Void   // true = fill, false = fit, nil = the other one

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let view = NativeScaleMTKView()
        renderer.configure(view)
        view.isOpaque = true
        view.backgroundColor = .black
        view.isMultipleTouchEnabled = true
        let c = context.coordinator
        let double = UITapGestureRecognizer(target: c, action: #selector(Coordinator.doubleTapped))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tapped))
        single.require(toFail: double)
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinched))
        [double, single, pinch].forEach(view.addGestureRecognizer)
        view.isAccessibilityElement = true
        view.accessibilityLabel = "Game picture"
        view.accessibilityHint = "Double-tap to show or hide the controls"
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onZoom = onZoom
    }

    final class Coordinator: NSObject {
        var onTap: () -> Void = {}
        var onZoom: (Bool?) -> Void = { _ in }
        @objc func tapped() { onTap() }
        @objc func doubleTapped() { onZoom(nil) }
        @objc func pinched(_ g: UIPinchGestureRecognizer) {
            guard g.state == .ended else { return }
            if g.scale > 1.1 { onZoom(true) } else if g.scale < 0.9 { onZoom(false) }
        }
    }
}

/// Draws at the panel's own pixels, also when the iPad is set to a scaled display mode (More Space).
final class NativeScaleMTKView: MTKView {
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let screen = window?.windowScene?.screen { contentScaleFactor = screen.nativeScale }
    }
}
