import Foundation
import IOSurface
import Metal
import QuartzCore
import os

/// Draws the desktop with Metal.
///
/// Why Metal: the engine publishes each picture as an `IOSurface`, and Metal
/// can sample an IOSurface directly as a texture with no copy and no
/// per-frame image conversion. Pan and zoom then redraw from the GPU without
/// touching pixels at all. This is the natural fit for the engine, and it
/// keeps full-desktop copies off the display path entirely.
///
/// Encoding and presenting run on a private serial queue, never on the main
/// thread, so rendering cannot delay touch handling.
final class DesktopRenderer: @unchecked Sendable {
    struct Frame: Sendable {
        /// Desktop corners in clip space: left, top, right, bottom.
        var left: Float, top: Float, right: Float, bottom: Float
        /// Nearest-neighbour sampling when Mac pixels are magnified enough
        /// to be seen individually; linear otherwise.
        var magnified: Bool
        var brightness: Float
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let linearSampler: MTLSamplerState
    private let nearestSampler: MTLSamplerState
    private let queue = DispatchQueue(label: "MiniBeach.render", qos: .userInteractive)

    // Touched only on `queue`.
    /// One texture per surface, each a zero-copy view of that surface. The
    /// engine cycles through a small fixed pool of surfaces, so this stays
    /// at a handful of entries; it is emptied when the pool changes.
    private var textures: [IOSurfaceID: MTLTexture] = [:]
    private var texturesMailbox: ObjectIdentifier?
    private var currentTexture: MTLTexture?

    /// True from the moment a frame is scheduled until the GPU has finished
    /// it. Only one frame is ever in flight, which bounds the render queue
    /// to a single item: a slow frame makes later ticks skip, it never
    /// builds a backlog.
    private let inFlight = OSAllocatedUnfairLock(initialState: false)

    /// The whole shader program: one textured quad, the Mac desktop,
    /// positioned by the viewport transform. Each vertex is (x, y, u, v).
    ///
    /// It is compiled from source when the renderer is created instead of
    /// from a `.metal` file at build time. Building `.metal` files needs
    /// Xcode's separately downloaded Metal Toolchain component; compiling
    /// this small program at launch keeps the project buildable on a stock
    /// Xcode install.
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    struct Uniforms {
        // 1.0 while live. Lower when the picture is a stale last frame, so
        // a frozen desktop is visibly not live.
        float brightness;
    };

    vertex VertexOut desktopVertex(uint vertexID [[vertex_id]],
                                   const device float4 *vertices [[buffer(0)]]) {
        VertexOut out;
        out.position = float4(vertices[vertexID].xy, 0.0, 1.0);
        out.uv = vertices[vertexID].zw;
        return out;
    }

    fragment float4 desktopFragment(VertexOut in [[stage_in]],
                                    texture2d<float> desktop [[texture(0)]],
                                    sampler desktopSampler [[sampler(0)]],
                                    constant Uniforms &uniforms [[buffer(0)]]) {
        // The fourth byte of each framebuffer pixel is padding, not alpha,
        // so alpha is forced to 1.
        float3 color = desktop.sample(desktopSampler, in.uv).rgb * uniforms.brightness;
        return float4(color, 1.0);
    }
    """

    /// Near-black surround so the Mac's content stays the focus.
    static let surround = MTLClearColor(red: 0.035, green: 0.035, blue: 0.04, alpha: 1)

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vertex = library.makeFunction(name: "desktopVertex"),
              let fragment = library.makeFunction(name: "desktopFragment") else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }

        func sampler(_ filter: MTLSamplerMinMagFilter) -> MTLSamplerState? {
            let descriptor = MTLSamplerDescriptor()
            descriptor.minFilter = .linear
            descriptor.magFilter = filter
            descriptor.sAddressMode = .clampToEdge
            descriptor.tAddressMode = .clampToEdge
            return device.makeSamplerState(descriptor: descriptor)
        }
        guard let linear = sampler(.linear), let nearest = sampler(.nearest) else { return nil }

        self.device = device
        self.commandQueue = commandQueue
        self.pipeline = pipeline
        self.linearSampler = linear
        self.nearestSampler = nearest
    }

    var metalDevice: MTLDevice { device }

    /// Schedules one frame. Returns false, without doing anything, when the
    /// previous frame is still in flight: the caller keeps its "needs frame"
    /// flag and tries again on the next display tick. Pictures published
    /// meanwhile replace each other in the mailbox, so the skipped
    /// presentation is simply superseded by the newest one.
    func render(mailbox: FrameMailbox?, into layer: CAMetalLayer, frame: Frame,
                signal: FrameSignal) -> Bool {
        let claimed = inFlight.withLock { busy -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard claimed else { return false }
        // CAMetalLayer is not declared Sendable, but `nextDrawable()` is
        // documented as callable from any thread and that is its only use
        // off the main thread here.
        nonisolated(unsafe) let layer = layer
        queue.async { [self] in
            if !draw(mailbox: mailbox, layer: layer, frame: frame, signal: signal) {
                inFlight.withLock { $0 = false }
            }
        }
        return true
    }

    /// Returns true if a command buffer was committed (its completion
    /// handler clears `inFlight`).
    private func draw(mailbox: FrameMailbox?, layer: CAMetalLayer, frame: Frame, signal: FrameSignal) -> Bool {
        let started = Diagnostics.now()
        // From here on, a new picture must schedule a new wake-up.
        signal.acknowledge()

        var changeTime: UInt64 = 0
        if let mailbox, let latest = mailbox.takeLatest() {
            changeTime = latest.changedAt
            if let texture = texture(for: latest.frame, mailboxID: ObjectIdentifier(mailbox)) {
                currentTexture = texture
            }
        }
        // With no picture from the current attempt yet, `currentTexture` is
        // still the last picture of the previous one. It is drawn dimmed
        // (see `Frame.brightness`) until new pixels arrive.
        guard let texture = currentTexture, let drawable = layer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else { return false }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = Self.surround
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }

        // Triangle strip: top-left, bottom-left, top-right, bottom-right.
        let vertices: [SIMD4<Float>] = [
            SIMD4(frame.left, frame.top, 0, 0),
            SIMD4(frame.left, frame.bottom, 0, 1),
            SIMD4(frame.right, frame.top, 1, 0),
            SIMD4(frame.right, frame.bottom, 1, 1),
        ]
        var brightness = frame.brightness
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(vertices, length: MemoryLayout<SIMD4<Float>>.stride * 4, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(frame.magnified ? nearestSampler : linearSampler, index: 0)
        encoder.setFragmentBytes(&brightness, length: MemoryLayout<Float>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        // Real on-glass time, reported by the system after the fact. The
        // Simulator does not provide it, so this timing exists on hardware
        // only and Simulator runs never produce a number for it.
        #if !targetEnvironment(simulator)
        if changeTime != 0 {
            drawable.addPresentedHandler { [changeTime] presented in
                guard presented.presentedTime > 0 else { return }
                Diagnostics.shared.record(.applyToPresent, from: changeTime,
                                          to: Diagnostics.nanoseconds(fromSystemUptime: presented.presentedTime))
            }
        }
        #endif
        commandBuffer.addCompletedHandler { [inFlight] _ in
            inFlight.withLock { $0 = false }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()

        Diagnostics.shared.record(.renderEncode, from: started)
        Diagnostics.shared.add(.framesPresented)
        return true
    }

    /// A texture that reads the surface's memory directly. Created once per
    /// surface and reused for every later frame that arrives in it.
    private func texture(for frame: FrameMailbox.Frame, mailboxID: ObjectIdentifier) -> MTLTexture? {
        if texturesMailbox != mailboxID {
            textures.removeAll()
            texturesMailbox = mailboxID
        }
        let id = IOSurfaceGetID(frame.surface)
        if let existing = textures[id], existing.width == frame.width, existing.height == frame.height {
            return existing
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: frame.width, height: frame.height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor, iosurface: frame.surface, plane: 0) else {
            return nil
        }
        // A resolution change brings a new pool; drop textures of old sizes.
        textures = textures.filter { $0.value.width == frame.width && $0.value.height == frame.height }
        textures[id] = texture
        return texture
    }
}
