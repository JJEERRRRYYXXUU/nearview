import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import MediaCore
import SharedProtocol

func check(_ code: OSStatus) throws {
    guard code == noErr else { throw Fault.hardware }
}

/// Only this generator is used for autonomous runs. The upper two strips encode
/// 64-bit IDs from left (LSB) to right. The center square toggles per input.
public final class SyntheticFrameSource: FrameSource {
    public let spec: VideoSpec
    private let pool: CVPixelBufferPool, base: CVPixelBuffer
    private let timer = Locked<DispatchSourceTimer?>(nil)
    private let queue = DispatchQueue(label: "nearview.synthetic", qos: .userInteractive)
    private let event = Locked<UInt64>(0)
    public let cursor = FrameCursor()
    private let frozen = Locked(false)
    /// Keep the 60 Hz callback workload and report no dirty rectangles.
    public func freeze(_ enabled: Bool) { frozen.withLock { $0 = enabled } }
    public static let patches: [(UInt8, UInt8, UInt8)] = [
        (16, 128, 128), (235, 128, 128), (63, 102, 240), (173, 42, 26), (32, 240, 118), (126, 128, 128),
    ]
    private let trace: Trace?
    private let onChange: Bool
    private let nextAllowed = Locked<UInt64>(0)
    public init(_ spec: VideoSpec, trace: Trace? = nil, onChange: Bool = false) throws {
        self.trace = trace
        self.onChange = onChange
        guard spec.width >= 960, spec.height >= 540 else { throw Fault.bounds }
        self.spec = spec
        let attrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: spec.width, kCVPixelBufferHeightKey: spec.height,
            kCVPixelBufferPixelFormatTypeKey: spec.pixelType, kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
        ]
        var created: CVPixelBufferPool?
        var image: CVPixelBuffer?
        try check(CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &created))
        guard let created else { throw Fault.capacity }
        pool = created
        try check(CVPixelBufferPoolCreatePixelBuffer(nil, created, &image))
        guard let image else { throw Fault.capacity }
        base = image
        try makeTemplate()
    }
    private func makeTemplate() throws {
        let w = spec.width
        let h = spec.height
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
            let raw = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { throw Fault.capacity }
        ctx.setFillColor(red: 0.06, green: 0.09, blue: 0.13, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let palette = [
            CGColor(red: 0.91, green: 0.94, blue: 0.97, alpha: 1),
            CGColor(red: 0.18, green: 0.86, blue: 0.97, alpha: 1),
            CGColor(red: 1, green: 0.44, blue: 0.28, alpha: 1), CGColor(red: 0.62, green: 0.94, blue: 0.38, alpha: 1),
        ]
        let lines = [
            "let viewport = Viewport(width: 1920, height: 1080)  // 60 Hz",
            "git status --short    |    swift test --parallel   零一二三",
            "if frame.id > previous { display(frame) }  0O 1lI []{}<>",
            "func render(_ texture: MTLTexture) throws -> Bool  #abcdef",
        ]
        for i in 0..<((h - 170) / 23) {
            let text = (String(format: "%03d  ", i) + lines[i % 4] + "       " + lines[(i + 2) % 4])
            let font = CTFontCreateWithName("Menlo" as CFString, CGFloat(12 + (i % 3) * 2), nil)
            let attr = NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): palette[i % 4],
                ])
            ctx.textPosition = CGPoint(x: 30, y: h - 170 - i * 23)
            CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        }
        try check(CVPixelBufferLockBaseAddress(base, []))
        defer { CVPixelBufferUnlockBaseAddress(base, []) }
        let y = Self.plane(base, 0)
        let uv = Self.plane(base, 1)
        let sy = CVPixelBufferGetBytesPerRowOfPlane(base, 0)
        let sc = CVPixelBufferGetBytesPerRowOfPlane(base, 1)
        let full = spec.fullRange
        for row in stride(from: 0, to: h, by: 2) {
            for x in stride(from: 0, to: w, by: 2) {
                var cb = 0.0
                var cr = 0.0
                for dy in 0...1 {
                    for dx in 0...1 {
                        let index = ((row + dy) * w + x + dx) * 4
                        let r = Double(raw[index])
                        let g = Double(raw[index + 1])
                        let b = Double(raw[index + 2])
                        let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                        y[(row + dy) * sy + x + dx] = UInt8(clamping: Int((full ? l : 16 + l * 219 / 255).rounded()))
                        cb += (b - l) / 1.8556
                        cr += (r - l) / 1.5748
                    }
                }
                let j = (row / 2) * sc + x
                let scale = (full ? 1.0 : 224.0 / 255.0) / 4.0
                uv[j] = UInt8(clamping: Int((128 + cb * scale).rounded()))
                uv[j + 1] = UInt8(clamping: Int((128 + cr * scale).rounded()))
            }
        }
        for (i, patch) in Self.patches.enumerated() {
            for row in 80..<144 {
                memset(y + row * sy + 32 + i * 110, Int32(patch.0), 96)
                if row % 2 == 0 {
                    for dx in stride(from: 0, to: 96, by: 2) {
                        let j = row / 2 * sc + 32 + i * 110 + dx
                        uv[j] = patch.1
                        uv[j + 1] = patch.2
                    }
                }
            }
        }
    }
    static func plane(_ pixel: CVPixelBuffer, _ i: Int) -> UnsafeMutablePointer<UInt8> {
        CVPixelBufferGetBaseAddressOfPlane(pixel, i)!.assumingMemoryBound(to: UInt8.self)
    }
    public func input(eventID: UInt64) {
        event.withLock { $0 = eventID }
        // Optional diagnostic for a desktop that only changes on input. One
        // coalescing timer, still limited to the advertised source rate. The
        // continuous scrolling benchmark remains a separate, fixed 60 Hz load.
        if onChange {
            timer.snapshot?.schedule(
                deadline: DispatchTime(uptimeNanoseconds: max(Mono.ns, nextAllowed.snapshot)),
                leeway: .microseconds(50))
        }
    }
    public func frame(id: UInt64) throws -> RawFrame {
        // A frame cannot contain an event that arrived after its source timestamp.
        // Snapshot the marker and F1 atomically, before copying either plane.
        let (stamp, eventID) = event.withLock { (Mono.ns, $0) }
        var out: CVPixelBuffer?
        let options = [kCVPixelBufferPoolAllocationThresholdKey: 5] as CFDictionary
        try check(CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, options, &out))
        guard let out else { throw Fault.capacity }
        try check(CVPixelBufferLockBaseAddress(base, .readOnly))
        defer { CVPixelBufferUnlockBaseAddress(base, .readOnly) }
        try check(CVPixelBufferLockBaseAddress(out, []))
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        let w = spec.width
        let h = spec.height
        for plane in 0...1 {
            let dst = Self.plane(out, plane)
            let src = Self.plane(base, plane)
            let step = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
            let srcStep = CVPixelBufferGetBytesPerRowOfPlane(base, plane)
            let height = h / (plane + 1)
            let top = 152 / (plane + 1)
            let scroll = Int((id % UInt64(h - 152)) * 4) / (plane + 1)
            if step == w && srcStep == w {
                // Three contiguous spans: fixed header, scroll body, wrapped tail.
                let skip = scroll % (height - top)
                let rows = height - top - skip
                memcpy(dst, src, w * top)
                memcpy(dst + w * top, src + w * (top + skip), w * rows)
                if skip > 0 { memcpy(dst + w * (top + rows), src + w * top, w * skip) }
            } else {
                for row in 0..<height {
                    let from = row < top ? row : top + (row - top + scroll) % (height - top)
                    memcpy(dst + step * row, src + srcStep * from, w)
                }
            }
        }
        let y = Self.plane(out, 0)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
        for (strip, code) in [id, eventID].enumerated() {
            for bit in 0..<64 {
                let white = code & (1 << bit) != 0
                for row in 0..<24 {
                    memset(y + (12 + strip * 32 + row) * ys + 32 + bit * 14, white ? 235 : 16, 14)
                }
            }
        }
        for row in (h / 2 - 52)..<(h / 2 + 52) { memset(y + ys * row + w / 2 - 52, eventID % 2 == 0 ? 16 : 235, 104) }
        let uv = Self.plane(out, 1)
        let cs = CVPixelBufferGetBytesPerRowOfPlane(out, 1)
        for row in (h / 4 - 26)..<(h / 4 + 26) { memset(uv + cs * row + w / 2 - 52, 128, 104) }
        spec.tag(out)
        return RawFrame(id: id, pixel: out, displayNS: stamp)
    }
    public func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
        // This fixture emulates a display clock. Ask for strict deadlines so
        // macOS timer coalescing cannot turn 60 Hz into an intermittent source.
        let next = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        if onChange {
            next.schedule(deadline: .now())
        } else {
            next.schedule(
                deadline: .now(), repeating: .nanoseconds(1_000_000_000 / spec.fps), leeway: .microseconds(150))
        }
        next.setEventHandler { [weak self] in
            guard let self else { return }
            if self.onChange {
                let earliest = self.nextAllowed.snapshot
                if Mono.ns < earliest {
                    self.timer.snapshot?.schedule(deadline: DispatchTime(uptimeNanoseconds: earliest))
                    return
                }
            }
            guard let id = cursor.next(changed: !frozen.snapshot) else {
                trace?.mark(.source)
                trace?.mark(.idle)
                return
            }
            do {
                let frame = try self.frame(id: id)
                if self.onChange {
                    self.nextAllowed.withLock { $0 = frame.displayNS + 1_000_000_000 / UInt64(self.spec.fps) }
                }
                self.trace?.mark(.source, id)
                self.trace?.mark(.f1, id, at: frame.displayNS)
                self.trace?.mark(.f2, id)
                self.trace?.mark(.captured, id)
                deliver(frame)
            } catch { failure(error) }
        }
        try timer.withLock { ref in
            guard ref == nil else {
                next.cancel()
                next.resume()
                throw Fault.state
            }
            ref = next
            next.resume()
        }
    }
    public func stop() async {
        timer.withLock {
            $0?.cancel()
            $0 = nil
        }
    }
    deinit { timer.snapshot?.cancel() }
}
