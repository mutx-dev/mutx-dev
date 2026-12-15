import Metal
import QuartzCore
import SwiftUI

/// Compile once off the UI thread during review. A menu-bar launch never creates a Metal device.
struct CleanupPipeline: Sendable {
    let queue: any MTLCommandQueue
    let state: any MTLRenderPipelineState

    static let prepare = Task.detached(priority: .userInitiated) { () -> CleanupPipeline? in
        guard let url = Bundle.main.url(forResource: "Cleanup", withExtension: "metallib"),
            let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
            let library = try? device.makeLibrary(URL: url)
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "cleanupVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "cleanupFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let state = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        return CleanupPipeline(queue: queue, state: state)
    }
}

struct CleanupSurface: NSViewRepresentable {
    let pipeline: CleanupPipeline
    let run: CleanupRunState

    func makeNSView(context: Context) -> DialView { DialView(pipeline, run: run) }
    func updateNSView(_ view: DialView, context: Context) { view.run = run }
    static func dismantleNSView(_ view: DialView, coordinator: ()) { view.stop() }

    final class DialView: NSView, @preconcurrency CAMetalDisplayLinkDelegate {
        private let pipeline: CleanupPipeline
        private let canvas = CAMetalLayer()
        private var link: CAMetalDisplayLink?
        var run: CleanupRunState

        init(_ pipeline: CleanupPipeline, run: CleanupRunState) {
            self.pipeline = pipeline
            self.run = run
            super.init(frame: .zero)
            canvas.device = pipeline.queue.device
            canvas.pixelFormat = .bgra8Unorm
            canvas.isOpaque = false
            wantsLayer = true
            layer?.addSublayer(canvas)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            let display = CAMetalDisplayLink(metalLayer: canvas)
            display.delegate = self
            display.preferredFrameLatency = 1
            link = display
            for event in [NSWindow.didChangeScreenNotification, NSWindow.didChangeOcclusionStateNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(updateDisplay), name: event, object: window)
            }
            updateDisplay()
            display.add(to: .main, forMode: .common)
        }

        func stop() {
            link?.invalidate()
            link = nil
            NotificationCenter.default.removeObserver(
                self, name: NSWindow.didChangeScreenNotification, object: nil)
            NotificationCenter.default.removeObserver(
                self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        }

        override func layout() {
            super.layout()
            updateDisplay()
        }

        @objc private func updateDisplay() {
            guard let window, let link else { return }
            link.isPaused = bounds.isEmpty || !window.occlusionState.contains(.visible)
            guard !bounds.isEmpty else { return }
            let rate = Float(min(120, max(1, window.screen?.maximumFramesPerSecond ?? 60)))
            link.preferredFrameRateRange = CAFrameRateRange(
                minimum: rate, maximum: rate, preferred: rate)
            let scale = window.backingScaleFactor
            let resolution = min(scale, 1600 / bounds.width, 960 / bounds.height)
            let width = (bounds.width * resolution).rounded(.up)
            let height = (bounds.height * resolution).rounded(.up)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            canvas.frame = bounds
            canvas.contentsScale = scale
            canvas.drawableSize = CGSize(width: width, height: height)
            CATransaction.commit()
        }

        func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
            guard let buffer = pipeline.queue.makeCommandBuffer() else { return }
            let texture = update.drawable.texture
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            let now = update.targetPresentationTimestamp
            let age = max(0, now - run.started)
            let time = min(age, 2.8) + max(0, age - 2.8) * 0.3
            let progress = run.phase(at: now)
            let opacity = min(1, age / 0.145) * (run.moved > 0 ? 1 : 1 - progress)
            var frame = (
                SIMD4(Float(texture.width), Float(texture.height), Float(run.level.rawValue), Float(time)),
                SIMD4<Float>(run.moved > 0 ? Float(progress) : 0, Float(opacity), 0, 0)
            )
            encoder.setRenderPipelineState(pipeline.state)
            encoder.setFragmentBytes(&frame, length: MemoryLayout.size(ofValue: frame), index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            buffer.commit()
            update.drawable.present()
        }
    }
}
