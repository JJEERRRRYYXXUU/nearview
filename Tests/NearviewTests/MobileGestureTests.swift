#if canImport(Testing)
import Foundation
import InputCore
import Testing

extension VerificationTests {
    @Test func mobilePinchTapPanAndScroll() {
        let a = CGPoint(x: 100, y: 100), b = CGPoint(x: 200, y: 100)
        let c = CGPoint(x: 110, y: 105), d = CGPoint(x: 210, y: 105)
        let center = CGPoint(x: 150, y: 100)
        var g = MobileGesture()
        for mode in [MobileGesture.Mode.touch, .trackpad, .inspect] {
            #expect(g.begin([a, b], time: 0, mode: mode).isEmpty)
            let action = g.move([c, d], time: 0.1)
            if mode == .trackpad {
                #expect(action == [.scroll(CGPoint(x: 10, y: 5))])
            } else {
                #expect(action == [.pan(factor: 1, focus: center, offset: CGSize(width: 10, height: 5))])
            }
            #expect(g.end(time: 0.2).isEmpty)
            #expect(g.end(time: 0.3).isEmpty)
            _ = g.begin([a, b], time: 1, mode: mode)
            #expect(g.move([CGPoint(x: 50, y: 100), CGPoint(x: 250, y: 100)], time: 1.1)
                    == [.pan(factor: 2, focus: center, offset: .zero)])
            #expect(g.end(time: 1.2).isEmpty)
            _ = g.begin([a], time: 2, mode: mode)
            _ = g.begin([a, b], time: 2.01, mode: mode)
            let right = g.end(time: 2.1)
            #expect(right == (mode == .inspect ? [] : [.click(center, secondary: true)]))
        }
        _ = g.begin([a, b], time: 2.5, mode: .trackpad, zoomed: true)
        #expect(g.move([c, d], time: 2.6) == [.pan(factor: 1, focus: center, offset: CGSize(width: 10, height: 5))])
        #expect(g.end(time: 2.7).isEmpty)
        _ = g.begin([a], time: 3, mode: .touch)
        #expect(g.move([c], time: 3.1) == [.absolute(c)])
        #expect(g.end(time: 3.2).isEmpty)
        _ = g.begin([a], time: 4, mode: .inspect)
        #expect(g.end(time: 4.1).isEmpty)
    }

    @Test func mobileDoubleTapOwnsPrimaryUntilCutoff() {
        let a = CGPoint(x: 100, y: 100), b = CGPoint(x: 108, y: 95)
        for cutoff in 0..<3 {
            var g = MobileGesture()
            _ = g.begin([a], time: 0, mode: .trackpad)
            #expect(g.end(time: 0.1) == [.click(a, secondary: false)])
            _ = g.begin([a], time: 0.25, mode: .trackpad)
            #expect(g.move([b], time: 0.375) == [.drag(true), .move(CGPoint(x: 8, y: -5), milliseconds: 125)])
            let release: [MobileGesture.Action]
            switch cutoff {
            case 0: release = g.end(time: 0.4)
            case 1: release = g.cancel()
            default: release = g.begin([a, b], time: 0.4, mode: .trackpad)
            }
            #expect(release == [.drag(false)])
            #expect(g.cancel().isEmpty)
            #expect(g.end(time: 0.55).isEmpty)
            _ = g.begin([a], time: 0.6, mode: .trackpad)
            #expect(g.move([b], time: 0.7).count == 1)
        }
    }
}
#endif
