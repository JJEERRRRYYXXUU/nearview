#if os(macOS)
import MediaCore
import SharedProtocol

/// Oversized IDRs can be re-encoded at a tighter rate, always from the
/// original pixel buffer. A discarded prediction cannot become a reference.
public enum BoundedVideo {
    public static func fit(
        _ unit: AccessUnit, frame: RawFrame, encoder: VideoEncoder, budget: WANBudget,
        refinement: Bool, trace: Trace? = nil
    ) throws -> AccessUnit? {
        trace?.mark(.codedAttemptBytes, count: unit.bytes.count)
        let limit = refinement ? budget.refinementBytes : budget.pictureBytes
        if unit.bytes.count <= limit { return unit }
        guard unit.sync && !refinement else { return nil }
        for qp in [38, 44, 50] {
            do {
                let next = try encoder.retrySync(frame, minimumQP: qp)
                trace?.mark(.codedAttemptBytes, count: next.bytes.count)
                if next.sync && next.bytes.count <= limit { return next }
            } catch EncodeDisposition.skipped { continue }
        }
        return nil
    }
}
#endif
