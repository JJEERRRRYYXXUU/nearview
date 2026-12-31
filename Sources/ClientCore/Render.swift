import AVFoundation
import CoreVideo
import MediaCore
import Metal
import QuartzCore
import SharedProtocol

public enum RenderPath: String, CaseIterable, Identifiable {
    case metal = "Metal"
    case sampleBuffer = "AVFoundation"
    public var id: String { rawValue }
}

public final class MetalRenderer {
    public let device: MTLDevice
    private let commands: MTLCommandQueue, pipeline: MTLRenderPipelineState, cache: CVMetalTextureCache
    private let slots = DispatchSemaphore(value: 2)
    private static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        struct Vertex { float4 position [[position]]; float2 uv; };
        vertex Vertex cover(uint i [[vertex_id]], constant float4 &crop [[buffer(0)]]) {
            float2 uv = float2((i<<1)&2, i&2);
            return {float4(uv.x*2-1, 1-uv.y*2, 0, 1), crop.xy + uv*crop.zw};
        }
        constexpr sampler smp(coord::normalized,address::clamp_to_edge,filter::linear);
        float luma(texture2d<float> y, float2 uv) {
            float2 size = float2(y.get_width(), y.get_height());
            float2 footprint = fwidth(uv);
            float scale = max(footprint.x * size.x, footprint.y * size.y);
            // Integrate a reduced pixel's footprint instead of aliasing a
            // single row of text. Keep chroma linear on its own NV12 plane.
            if (scale > 1.05) {
                float2 d = 0.25 * footprint;
                return 0.25 * (y.sample(smp, uv-d).r + y.sample(smp, uv+d).r
                    + y.sample(smp, uv+float2(d.x,-d.y)).r + y.sample(smp, uv+float2(-d.x,d.y)).r);
            }
            if (scale >= 0.9999) return y.sample(smp, uv).r;
            // Separable Catmull-Rom. Combine the two positive centre taps
            // in hardware, for nine samples instead of sixteen.
            float2 p = uv * size - 0.5;
            float2 f = fract(p), c = floor(p) + 0.5;
            float2 a = -0.5 * f * (1-f) * (1-f);
            float2 b = f * (0.5 + f * (2 - 1.5*f));
            float2 d = -0.5 * f * f * (1-f);
            float2 m = 1 - a - d;
            float2 w[3] = { a, m, d };
            float2 t[3] = { (c-1)/size, (c+b/m)/size, (c+1)/size };
            float result = 0, centre = 0;
            for (int i=0; i<3; ++i) {
                for (int j=0; j<3; ++j) {
                    float tap = y.sample(smp, float2(t[i].x,t[j].y)).r;
                    if (i == 1 && j == 1) centre = tap;
                    result += w[i].x * w[j].y * tap;
                }
            }
            return clamp(result, centre - 0.08, centre + 0.08);
        }
        fragment float4 bt709(Vertex v [[stage_in]],texture2d<float> y [[texture(0)]],
                             texture2d<float> cbcr [[texture(1)]],constant uint &full [[buffer(0)]]) {
            float Y = luma(y, v.uv);
            float2 C=cbcr.sample(smp,v.uv).rg-float2(128.0/255.0);
            if (!full) { Y=(Y*255.0-16.0)/219.0; C*=255.0/224.0; }
            return float4(saturate(float3(Y+1.5748*C.y,Y-0.187324*C.x-0.468124*C.y,Y+1.8556*C.x)),1);
        }
        """
    public convenience init() throws { try self.init(prepared: nil) }
    init(prepared: MTLRenderPipelineState?) throws {
        guard let device = prepared?.device ?? MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else {
            throw Fault.hardware
        }
        self.device = device
        commands = queue
        var textures: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &textures) == kCVReturnSuccess, let textures else {
            throw Fault.hardware
        }
        cache = textures
        pipeline = try prepared ?? Self.compile(on: device)
    }
    static func compile(on device: MTLDevice) throws -> MTLRenderPipelineState {
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "cover")
        descriptor.fragmentFunction = library.makeFunction(name: "bt709")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try device.makeRenderPipelineState(descriptor: descriptor)
    }
    private func wrap(_ pixel: CVPixelBuffer, _ index: Int, _ format: MTLPixelFormat) throws -> CVMetalTexture {
        var ref: CVMetalTexture?
        guard
            CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixel, nil, format,
                CVPixelBufferGetWidthOfPlane(pixel, index), CVPixelBufferGetHeightOfPlane(pixel, index), index, &ref)
                == kCVReturnSuccess, let ref
        else { throw Fault.hardware }
        return ref
    }
    public func target(width: Int, height: Int) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { throw Fault.hardware }
        return texture
    }
    /// Benchmark callers can supply an offscreen target. Only an actual drawable can produce F11.
    @discardableResult
    public func draw(
        _ frame: RawFrame, to output: MTLTexture, drawable: CAMetalDrawable? = nil, trace: Trace?, event: UInt64? = nil,
        wait: Bool = false, source: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        layout: RetinaLayout? = nil, stillCurrent: () -> Bool = { true }, onPresentation: ((Bool) -> Void)? = nil
    ) throws -> Bool {
        guard slots.wait(timeout: .now()) == .success else { return false }
        var committed = false
        defer { if !committed { slots.signal() } }
        let image = frame.pixel
        let type = CVPixelBufferGetPixelFormatType(image)
        guard
            type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                || type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            CVPixelBufferGetPlaneCount(image) == 2
        else { throw Fault.format }
        let y = try wrap(image, 0, .r8Unorm)
        let uv = try wrap(image, 1, .rg8Unorm)
        guard let yt = CVMetalTextureGetTexture(y), let ct = CVMetalTextureGetTexture(uv),
            let command = commands.makeCommandBuffer()
        else { throw Fault.hardware }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        // An in-flight drawable during rotation can still have the previous
        // dimensions. Scale the viewport to that texture, never the layer.
        let target = CGRect(x: 0, y: 0, width: output.width, height: output.height)
        var destination = target
        if let layout {
            let x = target.width / layout.pixels.width, y = target.height / layout.pixels.height
            destination = layout.destination.applying(CGAffineTransform(scaleX: x, y: y)).integral.intersection(target)
            guard !destination.isEmpty else { return false }
        }
        let letterbox = destination != target
        pass.colorAttachments[0].loadAction = letterbox ? .clear : .dontCare
        if letterbox {
            pass.colorAttachments[0].clearColor = MTLClearColorMake(14.0/255, 17.0/255, 23.0/255, 1)
        }
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { throw Fault.hardware }
        encoder.setRenderPipelineState(pipeline)
        if letterbox {
            encoder.setViewport(MTLViewport(originX: destination.minX, originY: destination.minY,
                                            width: destination.width, height: destination.height, znear: 0, zfar: 1))
            // The oversized cover triangle must never paint outside this viewport.
            encoder.setScissorRect(MTLScissorRect(x: Int(destination.minX), y: Int(destination.minY),
                                                   width: Int(destination.width), height: Int(destination.height)))
        }
        let source = layout?.source ?? source
        var crop = SIMD4<Float>(Float(source.minX), Float(source.minY), Float(source.width), Float(source.height))
        encoder.setVertexBytes(&crop, length: MemoryLayout.size(ofValue: crop), index: 0)
        encoder.setFragmentTexture(yt, index: 0)
        encoder.setFragmentTexture(ct, index: 1)
        var full: UInt32 = type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 1 : 0
        encoder.setFragmentBytes(&full, length: 4, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        guard stillCurrent() else { return false }
        let id = frame.id
        let measuring = drawable != nil
        command.addCompletedHandler { [slots] buffer in
            withExtendedLifetime((image, y, uv)) {}
            if buffer.status == .error { trace?.mark(.failure, id, count: 1) }
            slots.signal()
            if measuring, buffer.status == .completed {
                let done = Mono.ns(seconds: buffer.gpuEndTime)
                if done > 0 { trace?.mark(.gpuDone, id, at: done) }
            }
        }
        if let drawable {
            #if !targetEnvironment(simulator)
            // The Simulator SDK lacks the presentation callback. Never substitute GPU time for F11.
            drawable.addPresentedHandler { presented in
                let stamp = Mono.ns(seconds: presented.presentedTime)
                guard stamp > 0 else {
                    trace?.mark(.failure, id, count: 2)
                    onPresentation?(false)
                    return
                }
                trace?.mark(.f11, id, event: event, at: stamp)
                trace?.mark(.presented, id, at: stamp)
                onPresentation?(true)
            }
            #endif
            command.present(drawable)
        }
        trace?.mark(.f10, id, event: event)
        committed = true
        command.commit()
        if wait {
            command.waitUntilCompleted()
            guard command.status == .completed else { throw Fault.hardware }
        }
        return true
    }
}
public final class SampleRenderer {
    public let layer = AVSampleBufferDisplayLayer()
    public init() { layer.videoGravity = .resizeAspect }
    @discardableResult
    public func enqueue(_ frame: RawFrame, trace: Trace?) throws -> Bool {
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return false }
        var format: CMVideoFormatDescription?
        guard
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: nil, imageBuffer: frame.pixel, formatDescriptionOut: &format) == noErr, let format
        else { throw Fault.format }
        var time = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(value: Int64(frame.id), timescale: 60),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: nil, imageBuffer: frame.pixel, formatDescription: format, sampleTiming: &time,
                sampleBufferOut: &sample) == noErr, let sample
        else { throw Fault.format }
        sample.sampleAttachments[0][.displayImmediately] = true
        trace?.mark(.f10, frame.id)
        renderer.enqueue(sample)
        return true
    }
    public func clear() { layer.sampleBufferRenderer.flush(removingDisplayedImage: true) }
}

/// One waiting decoded frame. Dispatch at most one wake-up per burst.
public final class FrameMailbox: @unchecked Sendable {
    private struct State {
        var frame: RawFrame?, lastDrawn: RawFrame?
        var last: UInt64 = 0
        var dropped = 0
        var wake: (() -> Void)?
        var subscriber: UInt64 = 0
        var closed = false
    }
    private let state = Locked(State())
    public init() {}
    @discardableResult public func bind(_ wake: (() -> Void)?) -> UInt64 {
        let token = nonce()
        let pending = state.withLock { s in
            guard !s.closed else { return false }
            s.subscriber = token
            s.wake = wake
            return s.frame != nil
        }
        if pending { wake?() }
        return token
    }
    public func unbind(_ token: UInt64) {
        state.withLock { s in
            if s.subscriber == token {
                s.subscriber = 0
                s.wake = nil
                s.lastDrawn = nil
            }
        }
    }
    func retainForLayout(_ frame: RawFrame, consumer: UInt64) {
        state.withLock { s in
            if consumer != 0, !s.closed, s.subscriber == consumer, frame.id == s.last { s.lastDrawn = frame }
        }
    }
    func still(for consumer: UInt64) -> RawFrame? {
        state.withLock { s in
            guard consumer != 0, !s.closed, s.subscriber == consumer, s.frame == nil,
                s.lastDrawn?.id == s.last else { return nil }
            return s.lastDrawn
        }
    }
    /// Recheck after texture setup, just before committing a presentation.
    public func isLatest(_ id: UInt64) -> Bool { state.withLock { !$0.closed && $0.last == id } }
    public var pendingID: UInt64? { state.withLock { $0.frame?.id } }
    /// Retry work that never reached the display, only if the frame and consumer are still current.
    @discardableResult public func restore(_ frame: RawFrame, consumer: UInt64) -> Bool {
        let result = state.withLock { s -> (Bool, (() -> Void)?) in
            guard consumer != 0, !s.closed, s.subscriber == consumer, s.last == frame.id, s.frame == nil else {
                return (false, nil)
            }
            s.frame = frame
            return (true, s.wake)
        }
        result.1?()
        return result.0
    }
    @discardableResult public func submit(_ frame: RawFrame) -> Bool {
        var replaced = false
        let signal = state.withLock { s -> (() -> Void)? in
            guard !s.closed, frame.id > s.last else { return nil }
            s.last = frame.id
            let kick = s.frame == nil
            if !kick {
                s.dropped += 1
                replaced = true
            }
            s.frame = frame
            return kick ? s.wake : nil
        }
        signal?()
        return replaced
    }
    public func pop(consumer: UInt64? = nil) -> RawFrame? {
        state.withLock { s in
            if let consumer, consumer == 0 || consumer != s.subscriber { return nil }
            defer { s.frame = nil }
            return s.frame
        }
    }
    public func pending(for consumer: UInt64) -> Bool {
        state.withLock { consumer != 0 && $0.subscriber == consumer && $0.frame != nil }
    }
    /// A geometry change installs a new surface. Invalidate the old token,
    /// including when the next geometry reuses a previous frame number.
    public func reset() {
        state.withLock { s in if !s.closed { s = State() } }
    }
    /// Terminal for this session. Ignore any decode that raced with Stop.
    public func close() {
        // Retain the aggregate for post-disconnect reports, never the image or callback.
        state.withLock { $0 = State(dropped: $0.dropped, closed: true) }
    }
    public var dropped: Int { state.withLock { $0.dropped } }
}
