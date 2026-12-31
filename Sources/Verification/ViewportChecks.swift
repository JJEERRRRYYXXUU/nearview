import ClientCore
import Foundation
import InputCore
import SharedProtocol

public enum ViewportChecks {
    public static func phoneZoomFocus() throws {
        let source = try Geometry(42, width: 1920, height: 1080)
        for size in [CGSize(width: 402, height: 748), CGSize(width: 750, height: 294), CGSize(width: 320, height: 480)]
        {
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            for offset: CGFloat in [-110, -32, 16, 130] {
                var state = ViewportState()
                let fit = try state.resolve(size: size, geometry: source)
                state.commit(
                    try fit.adjusted(factor: 2, focus: center, translation: CGSize(width: offset, height: -offset)))
                let original = try state.resolve(size: size, geometry: source).content(at: center)
                for _ in 1...7 {
                    state.zoomIn()
                    let view = try state.resolve(size: size, geometry: source)
                    let point = try view.local(original)
                    try require(
                        hypot(point.x - center.x, point.y - center.y) < 0.0001, "Zoom in moved center after panning")
                }
                try require(state.zoom == 4, "phone zoom cap")
            }
        }
    }

    public static func phoneRotationReset() throws {
        let source = try Geometry(52, width: 1920, height: 1080)
        let portrait = CGSize(width: 402, height: 748)
        let landscape = CGSize(width: 750, height: 294)
        var position = ViewportState()
        for size in [portrait, landscape, portrait] {
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let fit = try position.resolve(size: size, geometry: source)
            let moved = try fit.adjusted(
                factor: 3 / fit.zoom, focus: center, translation: CGSize(width: 50, height: 40))
            position.commit(moved)
            try require(position.pan.width == 50 && position.zoom == 3, "pan was lost during zoom")
            position.recenter()
            let rotated = try position.resolve(size: size == portrait ? landscape : portrait, geometry: source)
            try require(rotated.zoom == 3 && rotated.pan == .zero, "stale pan survived rotation")
            position.select(PhoneFit.initial(for: rotated.size), in: rotated, density: 3)
            try require(position.zoom == (rotated.size == portrait ? 2 : 1) && position.pan == .zero,
                        "rotation did not restore phone preset")
            let selected = try position.resolve(size: rotated.size, geometry: source)
            let point = try selected.content(at: CGPoint(x: rotated.size.width / 2, y: rotated.size.height / 2))
            try require(abs(point.x - 0.5) < 0.0001 && abs(point.y - 0.5) < 0.0001, "rotation center mismatch")
        }
        let reset = try ViewportState().resolve(size: portrait, geometry: source)
        try require(reset.zoom == 1 && reset.pan == .zero && reset.frame.width == portrait.width, "session reset")
    }

    private static func pointerBursts() throws {
        var pointer = try DisplayPointer(bounds: CGRect(x: -1600, y: 80, width: 1600, height: 900))
        let p = try ContentPoint(x: 1, y: 1, generation: 1)
        let last = pointer.position(p)
        try require(last == CGPoint(x: -1, y: 979), "negative display origin and final pixel")
        try require(pointer.current(at: 1) { nil } == nil, "no invented pointer location")
        pointer.submitted(last, at: 10)
        let stale = CGPoint(x: -500, y: 500)
        try require(pointer.current(at: 1_000_010) { stale } == last, "click immediately after positioning")
        try require(pointer.current(at: 33_333_344) { stale } == stale, "rebase on local pointer")
        try require(pointer.current(at: 50_000_010) { nil } == nil, "fail closed on missing cursor")
        try require(pointer.current(at: 50_000_010, releasing: true) { nil } == last, "release uses last safe point")
        for n in 1...50 {
            let now = 10 + UInt64(n) * 1_000_000
            guard let at = pointer.current(at: now, sample: { stale }) else { throw Fault.missing }
            pointer.submitted(CGPoint(x: at.x - 0.25, y: at.y + 1), at: now)
        }
        try require(
            pointer.current(at: 51_000_010) { stale } == CGPoint(x: -13.5, y: 979), "motion burst and confinement")
    }
    public static func run() throws {
        let geometry = try Geometry(91, width: 1920, height: 1080)
        var checked = 0
        for turn in Turn.allCases {
            for size in [
                CGSize(width: 393, height: 852), CGSize(width: 852, height: 393), CGSize(width: 320, height: 480),
                CGSize(width: 1024, height: 768),
            ] {
                for z: CGFloat in [1, 1.5, 3, 6] {
                    for pan in [CGSize.zero, CGSize(width: 40, height: -10), CGSize(width: -100, height: 100)] {
                        let v = try Viewport(size: size, geometry: geometry, rotation: turn, zoom: z, pan: pan)
                        for iy in 1..<12 {
                            for ix in 1..<12 {
                                let p = CGPoint(x: size.width * CGFloat(ix) / 12, y: size.height * CGFloat(iy) / 12)
                                guard v.frame.contains(p) else { continue }
                                let inverse = try v.local(v.content(at: p))
                                try require(hypot(p.x - inverse.x, p.y - inverse.y) < 0.0001, "coordinate round trip")
                                checked += 1
                            }
                        }
                    }
                }
            }
        }
        let fit = try Viewport(size: CGSize(width: 320, height: 640), geometry: geometry)
        let middle = try fit.content(at: CGPoint(x: 160, y: 320))
        try require(middle.x == 0.5 && middle.y == 0.5, "aspect fit center")
        try mustReject("letterbox") { _ = try fit.content(at: CGPoint(x: 150, y: 40)) }
        try mustReject("offscreen") { _ = try fit.content(at: CGPoint(x: -1, y: 320)) }
        try mustReject("stale mapping") { _ = try fit.local(ContentPoint(x: 0, y: 0, generation: 90)) }
        try mustReject("NaN") { _ = try ContentPoint(x: .nan, y: 0, generation: 1) }
        let next = try fit.adjusted(factor: 3, focus: CGPoint(x: 120, y: 320), translation: .zero)
        let focus = try next.content(at: CGPoint(x: 120, y: 320))
        try require(focus.x == 0.375 && focus.y == 0.5, "zoom anchor")
        // A pinch around a word should preserve that word's position even with a simultaneous drag.
        // Matching aspect ratios here keep the requested movement inside the allowable pan.
        for rotation in Turn.allCases {
            let wide = rotation.rawValue % 2 == 0
            let canvas = CGSize(width: wide ? 640 : 360, height: wide ? 360 : 640)
            let base = try Viewport(size: canvas, geometry: geometry, rotation: rotation)
            for fraction in [0.25, 0.5, 0.75] as [CGFloat] {
                let finger = CGPoint(x: canvas.width * fraction, y: canvas.height * (1 - fraction))
                let target = try base.content(at: finger)
                for factor in [1.5, 3, 6, 10] as [CGFloat] {
                    let delta = CGSize(width: 10, height: -12)
                    let magnified = try base.adjusted(factor: factor, focus: finger, translation: delta)
                    let word = try magnified.local(target)
                    try require(
                        abs(word.x - finger.x - delta.width) < 0.0001 && abs(word.y - finger.y - delta.height) < 0.0001,
                        "pinch and drag anchor")
                    try require(magnified.zoom == min(factor, 4), "zoom ceiling")
                    let restored = try magnified.adjusted(factor: 0.01, focus: word, translation: .zero)
                    try require(restored.zoom == 1 && restored.pan == .zero, "return to fit")
                }
            }
        }
        try mustReject("non-finite pinch") { _ = try fit.adjusted(factor: .nan, focus: .zero, translation: .zero) }
        try mustReject("non-finite gesture center") {
            _ = try fit.adjusted(factor: 2, focus: CGPoint(x: CGFloat.infinity, y: 0), translation: .zero)
        }
        try pointerBursts()
        var policy = MobilePolicy()
        try require(policy.masked && !policy.connected, "launch veil")
        policy.apply(.foreground)
        policy.apply(.connected)
        policy.apply(.localGrant)
        try require(policy.interactive, "local activation")
        let actions = policy.apply(.background)
        try require(
            actions == [.mask, .release, .disconnect] && !policy.interactive && policy.masked, "background order")
        policy.apply(.foreground)
        try require(!policy.connected && !policy.interactive, "no autoconnect")
        for wifi in [true, false] {
            for cell in [true, false] {
                for up in [true, false] {
                    policy.apply(.foreground)
                    policy.apply(.connected)
                    policy.apply(.localGrant)
                    let effects = policy.apply(.network(wifi: wifi, cellular: cell, available: up))
                    let safe = wifi && !cell && up
                    try require(
                        policy.connected == safe && policy.interactive == safe && effects.isEmpty == safe, "Wi-Fi only")
                }
            }
        }
        print(
            "\(checked) coordinate inversions; 48 pinch-and-drag anchors; 8 path combinations; veil → release → disconnect"
        )
    }
}
