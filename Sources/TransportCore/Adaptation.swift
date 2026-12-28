import Foundation
import SharedProtocol

public struct Feedback {
    public let rttMS: Double, ageMS: Double, loss: Double, thermal: Int
    public init(rttMS: Double, ageMS: Double, loss: Double, thermal: Int) {
        self.rttMS = rttMS
        self.ageMS = ageMS
        self.loss = loss
        self.thermal = thermal
    }
}
/// Fast decreases and slow, bounded probes. The configured preset is a ceiling.
/// Two and four Mb/s are emergency rungs for links that cannot carry the lowest normal preset.
public struct BitrateController {
    public let ceiling: Int
    public private(set) var rate: Int
    private var smoothedLoss = 0.0
    private var minimum = Double.infinity, lastDecision: UInt64?, steadySince: UInt64?
    public init(ceiling: Int) {
        self.ceiling = max(2, min(30, ceiling))
        self.rate = self.ceiling
    }
    @discardableResult public mutating func observe(_ info: Feedback, at now: UInt64) -> Int {
        if let last = lastDecision, now < last || now - last < 250_000_000 { return rate }
        lastDecision = now
        let valid =
            info.rttMS.isFinite && info.ageMS.isFinite && info.loss.isFinite && info.rttMS >= 0 && info.ageMS >= 0
            && (0...1).contains(info.loss) && (0...3).contains(info.thermal)
        if valid && info.rttMS > 0 { minimum = min(minimum, info.rttMS) }
        let growth = max(0, info.rttMS - minimum)
        smoothedLoss = valid ? 0.8 * smoothedLoss + 0.2 * info.loss : 1
        let steps = ([2, 4] + VideoSpec.ladder).filter { $0 <= ceiling }
        let severe =
            !valid || info.thermal >= 3 || info.ageMS >= 80 || smoothedLoss >= 0.025 || info.loss >= 0.08
            || growth >= 40
        if severe || info.thermal >= 2 || smoothedLoss >= 0.008 || growth >= 15 || info.ageMS >= 35 {
            let wanted = Double(rate) * (severe ? 0.55 : 0.83)
            rate = steps.last(where: { Double($0) <= wanted }) ?? 2
            steadySince = nil
        } else if growth < 6 && info.ageMS < 14 && smoothedLoss < 0.004 && info.thermal < 2 {
            if let start = steadySince, now >= start, now - start >= 5_000_000_000 {
                rate = steps.first(where: { $0 > rate }) ?? ceiling
                steadySince = now
            } else if steadySince == nil {
                steadySince = now
            }
        } else {
            steadySince = nil
        }
        return rate
    }
}
public struct RefreshGate {
    private var last: UInt64?
    private var pending = false
    public init() {}
    public mutating func request() { pending = true }
    public mutating func consume(at now: UInt64) -> Bool {
        guard pending else { return false }
        if let last, now < last || now - last < 250_000_000 { return false }
        last = now
        pending = false
        return true
    }
}
