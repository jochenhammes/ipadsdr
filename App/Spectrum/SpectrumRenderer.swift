import MetalKit
import SDRCore

/// Aufteilung der Spektrumansicht in Punkten; Renderer, Beschriftung und
/// Gesten rechnen damit.
struct SpectrumLayout: Equatable {
    static let axisHeight = 26.0

    var height: Double
    var share: Double

    var curveHeight: Double { max((height - SpectrumLayout.axisHeight) * share, 1) }
    var waterfallTop: Double { curveHeight + SpectrumLayout.axisHeight }
}

/// Zeichnet Kurve und Wasserfall.
///
/// Der Wasserfall ist eine Ringtextur mit Pegeln in dB, eine Zeile je
/// Spektrum. Farben und Frequenzlage entstehen erst im Shader; dadurch wirken
/// Pegelregler, Vergrößern und Umstimmen auch auf die Vergangenheit.
@MainActor final class SpectrumRenderer: NSObject, MTKViewDelegate {

    struct Scene: Equatable {
        var window: FrequencyWindow
        var levels: LevelRange
        var colorMap: ColorMap
        var share: Double
    }

    // Muss zu Shaders.metal passen.
    private struct Uniforms {
        var size: SIMD2<Float>
        var curveHeight: Float
        var waterfallTop: Float
        var rowHeight: Float
        var viewSpan: Float
        var low: Float
        var high: Float
        var bins: Float
        var pixelsPerPoint: Float
        var rows: UInt32
        var newest: UInt32
        var filled: UInt32
    }

    private struct Row {
        var offset: Float
        var span: Float
    }

    private static let rows = 1024
    private static let framesInFlight = 3

    var scene: Scene { didSet { if scene != oldValue { needsDisplay = true } } }

    private let store: SpectrumStore
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLRenderPipelineState
    private let available = DispatchSemaphore(value: framesInFlight)
    private var rowBuffers: [any MTLBuffer] = []
    private var levelBuffers: [(any MTLBuffer)?] = Array(repeating: nil, count: framesInFlight)
    private var frame = 0

    private var history: (any MTLTexture)?
    private var positions: [(center: Double, span: Double)] = []
    private var newest = 0
    private var filled = 0
    private var colors: (any MTLTexture)?
    private var loadedMap: ColorMap?
    private var needsDisplay = true

    init?(view: MTKView, store: SpectrumStore, scene: Scene) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "spectrumVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "spectrumFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.store = store
        self.scene = scene
        super.init()
        let length = SpectrumRenderer.rows * MemoryLayout<Row>.stride
        for _ in 0..<SpectrumRenderer.framesInFlight {
            guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else { return nil }
            rowBuffers.append(buffer)
        }
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.preferredFramesPerSecond = 120
        view.delegate = self
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { needsDisplay = true }

    func draw(in view: MTKView) {
        takeRows()
        // Ohne Neuigkeiten nicht zeichnen; das spart Strom.
        guard needsDisplay, view.drawableSize.width >= 1, view.bounds.height > 0 else { return }
        if history == nil { makeHistory(bins: 1024) }
        loadColors()
        guard available.wait(timeout: .now()) == .success else { return }
        guard let history, let colors, let levels = updateLevels(columns: Int(view.drawableSize.width)),
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            available.signal()
            return
        }
        needsDisplay = false

        let rows = rowBuffers[frame]
        let target = rows.contents().bindMemory(to: Row.self, capacity: SpectrumRenderer.rows)
        for (n, position) in positions.enumerated() {
            target[n] = Row(offset: Float(position.center - scene.window.center), span: Float(position.span))
        }
        let scale = view.drawableSize.height / view.bounds.height
        let layout = SpectrumLayout(height: view.bounds.height, share: scene.share)
        var uniforms = Uniforms(
            size: [Float(view.drawableSize.width), Float(view.drawableSize.height)],
            curveHeight: Float(layout.curveHeight * scale), waterfallTop: Float(layout.waterfallTop * scale),
            rowHeight: Float(scale), viewSpan: Float(scene.window.span),
            low: Float(scene.levels.low), high: Float(scene.levels.high),
            bins: Float(history.width), pixelsPerPoint: Float(scale),
            rows: UInt32(SpectrumRenderer.rows), newest: UInt32(newest), filled: UInt32(filled))

        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBuffer(rows, offset: 0, index: 1)
        encoder.setFragmentBuffer(levels, offset: 0, index: 2)
        encoder.setFragmentTexture(history, index: 0)
        encoder.setFragmentTexture(colors, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        SpectrumRenderer.signal(available, after: commands)
        commands.present(drawable)
        commands.commit()
        frame = (frame + 1) % SpectrumRenderer.framesInFlight
    }

    /// Der Rückruf kommt auf einem Thread von Metal.
    private nonisolated static func signal(_ semaphore: DispatchSemaphore, after commands: any MTLCommandBuffer) {
        commands.addCompletedHandler { _ in semaphore.signal() }
    }

    private func takeRows() {
        for row in store.takeRows() {
            if history?.width != row.levels.count { makeHistory(bins: row.levels.count) }
            guard let history else { return }
            newest = (newest + 1) % SpectrumRenderer.rows
            filled = min(filled + 1, SpectrumRenderer.rows)
            positions[newest] = (row.center, row.span)
            row.levels.withUnsafeBytes {
                history.replace(region: MTLRegionMake2D(0, newest, row.levels.count, 1), mipmapLevel: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: $0.count)
            }
            needsDisplay = true
        }
    }

    private func makeHistory(bins: Int) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float, width: bins, height: SpectrumRenderer.rows, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        history = device.makeTexture(descriptor: descriptor)
        positions = Array(repeating: (0, 1), count: SpectrumRenderer.rows)
        newest = 0
        filled = 0
    }

    private func loadColors() {
        guard loadedMap != scene.colorMap else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 256, height: 1, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        colors = device.makeTexture(descriptor: descriptor)
        colors?.replace(region: MTLRegionMake2D(0, 0, 256, 1), mipmapLevel: 0,
                        withBytes: scene.colorMap.table, bytesPerRow: 1024)
        loadedMap = scene.colorMap
    }

    private func updateLevels(columns: Int) -> (any MTLBuffer)? {
        let length = columns * MemoryLayout<Float>.stride
        if (levelBuffers[frame]?.length ?? 0) < length {
            levelBuffers[frame] = device.makeBuffer(length: length, options: .storageModeShared)
        }
        guard let buffer = levelBuffers[frame] else { return nil }
        let trace = store.current.map {
            SpectrumTrace.levels(of: $0, in: scene.window, columns: columns, outside: -300)
        } ?? [Float](repeating: -300, count: columns)
        trace.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: min($0.count, length)) }
        return buffer
    }
}
