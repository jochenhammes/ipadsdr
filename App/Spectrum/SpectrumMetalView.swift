import MetalKit
import SDRCore
import SwiftUI

struct SpectrumMetalView: UIViewRepresentable {

    let store: SpectrumStore
    let scene: SpectrumRenderer.Scene

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.isOpaque = true
        context.coordinator.renderer = SpectrumRenderer(view: view, store: store, scene: scene)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.renderer?.scene = scene
    }

    @MainActor final class Coordinator {
        var renderer: SpectrumRenderer?
    }
}
