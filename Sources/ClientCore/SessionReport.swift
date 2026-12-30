#if os(macOS)
import ApplicationServices
import Darwin
import Foundation
import SharedProtocol

/// Local preflights are evaluated only on export. There is no permission
/// request, session ID, device name, arbitrary error, URL or media input here.
public struct ReportEnvironment: Sendable {
    let version: OperatingSystemVersion, chip: String
    let screenRecording: Bool, accessibility: Bool, thermal: ProcessInfo.ThermalState

    public init(
        version: OperatingSystemVersion, brand: String, screenRecording: Bool, accessibility: Bool,
        thermal: ProcessInfo.ThermalState
    ) {
        self.version = version
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.thermal = thermal
        // Never echo a machine-provided string. Return only a known model label.
        let chips = (1...9).flatMap { n in ["", " Pro", " Max", " Ultra"].map { "Apple M\(n)\($0)" } }
        chip = chips.first(where: { $0 == brand }) ?? "Unknown"
    }

    public static func current() -> Self {
        var data = [CChar](repeating: 0, count: 128)
        var length = data.count
        let result = sysctlbyname("machdep.cpu.brand_string", &data, &length, nil, 0)
        let brand =
            result == 0
            ? String(decoding: data.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
        return Self(
            version: ProcessInfo.processInfo.operatingSystemVersion, brand: brand,
            screenRecording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted(),
            thermal: ProcessInfo.processInfo.thermalState)
    }
    var heat: String {
        switch thermal {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}

extension DisplayMode {
    public var label: String {
        switch self {
        case .off: return "Off"
        case .on: return "On"
        case .sampleBuffer: return "N/A (AVFoundation)"
        case .unknown: return "—"
        }
    }
}
extension VideoSpec {
    public var codecLabel: String { preset.hevc ? "HEVC" : "H.264" }
    public var streamSize: String { "\(width) × \(height)" }
}

public enum SessionReport {
    public static func markdown(_ session: SessionSnapshot, environment env: ReportEnvironment) -> String {
        let host = session.host
        let viewer = session.viewer
        let version = env.version
        let capture: String
        switch host?.capture ?? .unknown {
        case .unknown: capture = "—"
        case .display: capture = "ScreenCaptureKit display"
        case .window: capture = "ScreenCaptureKit window"
        case .displayBGRA: capture = "ScreenCaptureKit display (BGRA)"
        case .windowBGRA: capture = "ScreenCaptureKit window (BGRA)"
        }
        let format =
            session.spec.map {
                "\($0.codecLabel) \($0.preset.lowLatency ? "low latency" : "RealTime") · \($0.streamSize) · \($0.fullRange ? "420f" : "420v")"
            } ?? "—"
        func flag(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "—" }
        func count(_ value: UInt32?) -> String { value.map(String.init) ?? "—" }
        func ms(_ value: Double) -> String { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value) }
        let codes = session.issues.map(\.code)
        let side = session.role == .host ? "Host" : "Viewer"
        let presented = (viewer?.display.metal == true) ? count(viewer?.presented) : "—"
        var lines = [
            "## Nearview session report · \(side)",
            "",
            "- macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) · \(env.chip) · Thermal \(env.heat) · \(session.seconds) s",
            "- Local permissions — Screen Recording \(env.screenRecording) · Accessibility \(env.accessibility)",
            "- Capture \(capture) · Stream \(format)",
            "- HW encode \(flag(host?.hardware)) · HW decode \(flag(viewer?.hardware)) · VSync \(viewer?.display.label ?? "—")",
            "- Captured \(count(host?.captured)) · Encoded \(count(host?.encoded)) · Decoded \(count(viewer?.decoded)) · Unique presented \(presented)",
            "- Dropped (host / viewer) \(count(host?.dropped)) / \(count(viewer?.dropped)) · Held-input cleanup attempts \(count(host?.cleanups))",
            "- Recent codes \(codes.isEmpty ? "none" : codes.joined(separator: ", "))",
            "",
            "| Latency (ms) | Samples | Median | p95 | p99 |",
            "|---|---:|---:|---:|---:|",
        ]
        let f = session.features
        var details = session.pipeline.lines.map { "- " + $0 }
        if let quality = session.quality {
            details.append("- \(quality.resolutionReading(session.spec)) · \(quality.detailReading) · Ceiling \(quality.ceilingMbps) Mb/s")
        }
        if let rate = session.videoKbps { details.append("- Recent video \(rate) kb/s") }
        if let path = session.path {
            details.append(
                "- \(session.route?.rawValue ?? path.linkReading) · RTT \(path.rttReading) · Target \(path.targetReading) · \(path.dropReading)"
            )
            details.append("- \(path.baselineReading) · \(path.delayReading)")
            if session.route == nil && path.highRTT {
                details.append("- \(PathStatistics.relayHint) · Route unconfirmed")
            }
        }
        if let audio = session.audio {
            details += audio.readings.map { "- " + $0 }
        }
        if f.hasAudio {
            details.append(
                "- Opus · Captured \(f.captured) · Encoded \(f.encoded) · Decoded \(f.decoded) · Buffer \(f.depthMS) ms · Drop observations \(f.audioDrops) · Unavailable \(f.audioUnavailable)"
            )
            details.append(
                "  Host and viewer counts are sampled separately. A sender discard can also appear as a receiver gap."
            )
        }
        if f.transfers > 0 { details.append("- Plain text transfers \(f.transfers)") }
        if f.activeKbps != nil || f.idleEntries > 0 {
            details.append(
                "- Refinements \(f.refinements) · Idle entries \(f.idleEntries) · Video active / idle (kb/s) \(count(f.activeKbps)) / \(count(f.idleKbps))"
            )
        }
        lines.insert(contentsOf: details, at: lines.count - 3)
        for metric in IntervalMetric.allCases {
            if let q = session.latency(metric) {
                lines.append("| \(metric.rawValue) | \(q.count) | \(ms(q.median)) | \(ms(q.p95)) | \(ms(q.p99)) |")
            } else if metric == .rtt {
                lines.append("| RTT | 0 | — | — | — |")
            }
        }
        lines += [
            "",
            "Latest 300 valid samples per local stage. Presentation timings reset on VSync change. Peer counts reflect the last exchange. — means unavailable.",
            "",
        ]
        return lines.joined(separator: "\n")
    }

    public static func filename(at date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS'Z'"
        return "nearview-session-\(formatter.string(from: date)).md"
    }

    /// Work from the bundle location, since Finder need not start in the checkout.
    public static func directory(for bundle: URL) -> URL? {
        let parent = bundle.deletingLastPathComponent()
        guard parent.lastPathComponent == "apps", parent.deletingLastPathComponent().lastPathComponent == ".build"
        else { return nil }
        return parent.deletingLastPathComponent().appendingPathComponent("reports", isDirectory: true)
    }

    /// Create with owner-only permissions and never overwrite a previous report.
    public static func save(
        _ session: SessionSnapshot, environment: ReportEnvironment, directory: URL, at date: Date = Date()
    ) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw Fault.missing }
        defer { close(folder) }
        let bytes = Data(markdown(session, environment: environment).utf8)
        for offset in 0..<100 {
            let name = filename(at: date.addingTimeInterval(Double(offset) / 1000))
            let fd = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if fd < 0 && errno == EEXIST { continue }
            guard fd >= 0 else { throw Fault.missing }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try output.write(contentsOf: bytes)
                try output.close()
                return directory.appendingPathComponent(name)
            } catch {
                try? output.close()
                unlinkat(folder, name, 0)
                throw error
            }
        }
        throw Fault.capacity
    }
}
#endif
