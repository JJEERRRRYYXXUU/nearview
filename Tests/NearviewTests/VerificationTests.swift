import Verification

#if canImport(Testing)
import Testing
@Suite("Nearview", .serialized)
struct VerificationTests {
    @Test func persistence() throws { try SessionChecks.persistence() }
    @Test @MainActor func liveLayer() async throws { try await SessionChecks.liveLayer() }
    @Test func metrics() throws { try SessionChecks.metrics() }
    @Test func modeChange() throws { try SessionChecks.modeChange() }
    @Test func reportFormatting() throws { try SessionChecks.reportFormatting() }
    @Test func reportPrivacy() throws { try SessionChecks.reportPrivacy() }
    @Test func fileSafety() throws { try SessionChecks.fileSafety() }
    @Test @MainActor func exportRecovery() async throws { try await SessionChecks.exportRecovery() }
    @Test func peerTelemetry() throws { try PipelineChecks.run(count: 120, metrics: true) }
    @Test func counterProtocol() throws { try SessionChecks.counterProtocol() }
    @Test func refreshDemand() throws { try PresentationChecks.refreshDemand() }
    @Test func finalCounters() throws { try PresentationChecks.finalCounters() }
    @Test func initialPicture() throws { try PresentationChecks.initialPicture() }
    @Test func retryBudget() throws { try PresentationChecks.retryBudget() }
    @Test func retrySuperseded() throws { try PresentationChecks.retrySuperseded() }
    @Test func lateFrameCutoff() throws { try PresentationChecks.lateFrameCutoff() }
    @Test func productionWiring() throws { try ReadinessChecks.productionWiring() }
    @Test func discovery() throws { try ReadinessChecks.discovery() }
    @Test func phoneLifecycle() throws { try ReadinessChecks.phoneLifecycle() }
    @Test func phoneGeometry() throws { try ReadinessChecks.phoneGeometry() }
    @Test func decoderLatency() throws { try ReadinessChecks.decoderLatency() }
    @Test func attendedMacClick() throws { try InputChecks.desktopClick() }
    @Test func sustainedBackpressure() throws { try PresentationChecks.sustainedBackpressure() }
    @Test func lastStaticFrame() throws { try PresentationChecks.lastStaticFrame() }
    @Test func missedTick() throws { try PresentationChecks.missedTick() }
    @Test func replaceSurface() throws { try PresentationChecks.replaceSurface() }
    @Test func boundedAdmission() throws { try MediaChecks.buffering() }
    @Test func interactive() throws { try InteractiveLab(trace: traceForTests()).exercise(events: 61) }
    @Test func impairedLoop() throws { try ImpairedLoop.run() }
    @Test func privacy() throws { try PrivacyChecks.run() }
    @Test func revoke() throws { try InteractiveLab(trace: traceForTests()).exercise(events: 9, revokeDevice: true) }
    @Test func faults() throws { try ImpairmentChecks.run() }
    @Test func quality() throws { _ = try QualityChecks.test() }
    @Test func input() throws { try InputChecks.run() }
    @Test func phoneZoomFocus() throws { try ViewportChecks.phoneZoomFocus() }
    @Test func phoneRotationReset() throws { try ViewportChecks.phoneRotationReset() }
    @Test func viewport() throws { try ViewportChecks.run() }
    @Test func outbox() throws { try NetworkChecks.outbox() }
    @Test func enrollment() throws { try NetworkChecks.enrollment() }
    @Test func wireProtocol() throws { try NetworkChecks.framing() }
    @Test func encoderPresets() throws { try MediaChecks.presetCoverage() }
    @Test func lanBurstWindow() throws { try MediaChecks.lanBurstWindow() }
    @Test func media() throws { try MediaChecks.testDefault() }
    @Test func shader() throws { try RenderChecks.run() }
    @Test func rejectedSetup() throws { try PipelineChecks.rejectedSetup() }
    @Test func explicitPort() throws { try PipelineChecks.explicitPort() }
    @Test func loopback() throws { try NetworkChecks.loopback(frames: 16) }
    @Test func streaming() throws { try PipelineChecks.run(count: 60) }
}
#else
import XCTest
final class VerificationTests: XCTestCase {
    func testPersistence() throws { try SessionChecks.persistence() }
    @MainActor func testLiveLayer() async throws { try await SessionChecks.liveLayer() }
    func testMetrics() throws { try SessionChecks.metrics() }
    func testModeChange() throws { try SessionChecks.modeChange() }
    func testReportFormatting() throws { try SessionChecks.reportFormatting() }
    func testReportPrivacy() throws { try SessionChecks.reportPrivacy() }
    func testFileSafety() throws { try SessionChecks.fileSafety() }
    @MainActor func testExportRecovery() async throws { try await SessionChecks.exportRecovery() }
    func testPeerTelemetry() throws { try PipelineChecks.run(count: 120, metrics: true) }
    func testCounterProtocol() throws { try SessionChecks.counterProtocol() }
    func testRefreshDemand() throws { try PresentationChecks.refreshDemand() }
    func testFinalCounters() throws { try PresentationChecks.finalCounters() }
    func testInitialPicture() throws { try PresentationChecks.initialPicture() }
    func testRetryBudget() throws { try PresentationChecks.retryBudget() }
    func testRetrySuperseded() throws { try PresentationChecks.retrySuperseded() }
    func testLateFrameCutoff() throws { try PresentationChecks.lateFrameCutoff() }
    func testProductionWiring() throws { try ReadinessChecks.productionWiring() }
    func testDiscovery() throws { try ReadinessChecks.discovery() }
    func testPhoneLifecycle() throws { try ReadinessChecks.phoneLifecycle() }
    func testPhoneGeometry() throws { try ReadinessChecks.phoneGeometry() }
    func testDecoderLatency() throws { try ReadinessChecks.decoderLatency() }
    func testAttendedMacClick() throws { try InputChecks.desktopClick() }
    func testSustainedBackpressure() throws { try PresentationChecks.sustainedBackpressure() }
    func testLastStaticFrame() throws { try PresentationChecks.lastStaticFrame() }
    func testMissedTick() throws { try PresentationChecks.missedTick() }
    func testReplaceSurface() throws { try PresentationChecks.replaceSurface() }
    func testAdmission() throws { try MediaChecks.buffering() }
    func testInteractive() throws { try InteractiveLab(trace: traceForTests()).exercise(events: 61) }
    func testImpaired() throws { try ImpairedLoop.run() }
    func testPrivacy() throws { try PrivacyChecks.run() }
    func testRevoke() throws { try InteractiveLab(trace: traceForTests()).exercise(events: 9, revokeDevice: true) }
    func testFaults() throws { try ImpairmentChecks.run() }
    func testQuality() throws { _ = try QualityChecks.test() }
    func testInput() throws { try InputChecks.run() }
    func testPhoneZoomFocus() throws { try ViewportChecks.phoneZoomFocus() }
    func testPhoneRotationReset() throws { try ViewportChecks.phoneRotationReset() }
    func testViewport() throws { try ViewportChecks.run() }
    func testOutbox() throws { try NetworkChecks.outbox() }
    func testEnrollment() throws { try NetworkChecks.enrollment() }
    func testWire() throws { try NetworkChecks.framing() }
    func testEncoderPresets() throws { try MediaChecks.presetCoverage() }
    func testLanBurstWindow() throws { try MediaChecks.lanBurstWindow() }
    func testMedia() throws { try MediaChecks.testDefault() }
    func testMetal() throws { try RenderChecks.run() }
    func testRejectedSetup() throws { try PipelineChecks.rejectedSetup() }
    func testExplicitPort() throws { try PipelineChecks.explicitPort() }
    func testNetwork() throws { try NetworkChecks.loopback(frames: 16) }
    func testStreaming() throws { try PipelineChecks.run(count: 60) }
}
#endif
