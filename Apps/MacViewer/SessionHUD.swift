import ClientCore
import SharedProtocol
import SwiftUI

struct ViewerCommands: Commands {
    let model: MacModel
    var body: some Commands {
        CommandMenu("Session") { ViewerMenuItems(model: model) }
    }
}

private struct ViewerMenuItems: View {
    @ObservedObject var model: MacModel
    var body: some View {
        Toggle("VSync · \(model.syncLabel)", isOn: $model.syncToDisplay)
            .keyboardShortcut("v", modifiers: [.command, .option])
            .disabled(model.path != .metal)
        Toggle("Show Telemetry HUD", isOn: $model.showHUD)
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(model.geometry == nil)
        Button("Show Session Controls") { model.chrome.reveal() }
            .keyboardShortcut("t", modifiers: [.option, .command])
            .disabled(model.geometry == nil)
        Button(model.interactive ? "Switch to View Only" : "Resume Interactive", action: model.toggleInput)
            .disabled(!model.canToggleInput)
        Divider()
        ReportMenuItem(model.reports)
        Button("Disconnect", action: model.disconnect)
            .keyboardShortcut(.cancelAction)
            .disabled(model.geometry == nil)
    }
}

struct TelemetryHUD: View {
    @ObservedObject var model: MacModel
    let trace: Trace
    let compact: Bool
    private func value(_ number: Double?, unit: String) -> String {
        guard let number else { return "—" }
        return String(format: "%.1f", number) + " " + unit
    }
    private func readout(_ name: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Text(name).foregroundStyle(.white.opacity(0.8))
            Text(text).fontWeight(.semibold)
        }.accessibilityElement(children: .combine)
    }
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let report = trace.metrics?.snapshot(for: .viewer)
            let hardware = report?.viewer?.hardware.map { $0 ? "HW decode" : "SW decode" } ?? "Decode —"
            let mode = report?.viewer?.display ?? .unknown
            let path = report?.path
            let rtt = report?.viewer?.rttUS.map { Double($0) / 1000 }
            let latency = report?.latency(.source)?.median
            VStack(alignment: .leading, spacing: 4) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    GridRow {
                        readout("Source", value(report?.sourceFPS, unit: "fps"))
                        readout("Metal", value(report?.metalFPS, unit: "fps"))
                    }
                    GridRow {
                        readout("RTT", path?.rttReading ?? value(rtt, unit: "ms"))
                        readout("Latency p50", value(latency, unit: "ms"))
                            .accessibilityLabel(
                                "Estimated median software latency \(value(latency, unit: "milliseconds"))")
                    }
                }
                if let report {
                    ForEach(report.pipeline.lines, id: \.self) { Text($0) }
                }
                if let quality = report?.quality, !compact {
                    Text(quality.resolutionReading(report?.spec))
                    Text(quality.detailReading).fontWeight(.semibold)
                }
                if let path {
                    Divider().overlay(.white.opacity(0.25)).padding(.vertical, 2)
                    HStack(spacing: 12) {
                        Text(report?.route?.rawValue ?? path.linkReading).fontWeight(.semibold)
                        readout("Target", path.targetReading)
                    }
                    if path.highRTT && report?.route == nil {
                        Label(PathStatistics.relayHint, systemImage: "exclamationmark.triangle")
                            .fontWeight(.semibold).foregroundStyle(.yellow)
                    }
                    if !compact {
                        Text(path.baselineReading)
                        Text(path.delayReading)
                        Text(path.dropReading)
                    }
                }
                if let f = report?.features, !compact {
                    if let audio = report?.audio {
                        ForEach(audio.readings, id: \.self) { Text($0) }
                        Text("\(f.depthMS) ms buffer · \(f.audioDropReading)")
                    } else if f.hasAudio {
                        Text(f.audioHostReading)
                        Text(f.audioViewerReading)
                        Text(f.audioDropReading)
                    }
                    if let rate = f.activeKbps {
                        Text("\(f.idle ? "Idle" : "Active") · Refined \(f.refinements) · Idle entries \(f.idleEntries)")
                        Text("Active / idle \(rate) / \(f.idleKbps.map(String.init) ?? "—") kb/s")
                    }
                }
                if !compact { Divider().overlay(.white.opacity(0.25)).padding(.vertical, 2) }
                Text("\(report?.spec?.codecLabel ?? "—") · \(hardware) · \(report?.spec?.streamSize ?? "—")")
                HStack(spacing: 8) {
                    Text("VSync \(mode.label)")
                    Label(
                        model.interactive ? "Interactive" : "View Only",
                        systemImage: model.interactive ? "cursorarrow.rays" : "lock.fill"
                    )
                    .foregroundStyle(model.interactive ? NearviewStyle.action : Color.white)
                }
            }
            .fixedSize()
            .font(.system(size: 12)).monospacedDigit().foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(NearviewStyle.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.24)) }
            .contentShape(Rectangle())
            // Consume local clicks above the approved click surface.
            .onTapGesture {}
            .help(
                "Unique source and Metal rates. Median software latency estimates source to presentation over up to 300 frames since the last VSync change."
            )
        }
    }
}
