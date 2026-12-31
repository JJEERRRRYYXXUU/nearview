#if os(macOS)
import AppKit
import SharedProtocol
import SwiftUI

/// No reference to a capture, connection, source list or input controller.
@MainActor public final class SessionReports: ObservableObject {
    public enum Phase { case ready, writing, saved, failed }
    @Published public private(set) var phase = Phase.ready
    private let role: SessionRole, directory: URL?
    private let environment: @Sendable () -> ReportEnvironment
    private var metrics: SessionMetrics?
    private var last: SessionSnapshot?
    private var reset: Task<Void, Never>?
    public init(
        _ role: SessionRole,
        directory: URL? = SessionReport.directory(for: Bundle.main.bundleURL),
        environment: @escaping @Sendable () -> ReportEnvironment = { ReportEnvironment.current() }
    ) {
        self.role = role
        self.directory = directory
        self.environment = environment
    }
    public func openTrace(record: Bool) throws -> Trace {
        do {
            let trace = try Trace.session(record: record, role: role == .host ? "host" : "mac")
            begin(trace.metrics)
            return trace
        } catch {
            begin(SessionMetrics())
            finish(.trace)
            throw error
        }
    }
    public func begin(_ metrics: SessionMetrics?) {
        last = nil
        self.metrics = metrics
    }
    public func finish(_ issue: SessionIssue? = nil) {
        guard let metrics else { return }
        if let issue { metrics.issue(issue) }
        last = metrics.snapshot(for: role)
        self.metrics = nil
    }
    public func snapshot() -> SessionSnapshot {
        metrics?.snapshot(for: role) ?? last ?? SessionMetrics().snapshot(for: role)
    }
    public var hint: String {
        switch phase {
        case .ready: return directory == nil ? "Export Session Report…" : "Export Session Report to .build/reports"
        case .writing: return "Saving session report…"
        case .saved: return directory == nil ? "Session report saved" : "Session report saved in .build/reports"
        case .failed: return "Report couldn’t be saved. Check folder access and free space, then try again."
        }
    }
    public func export() {
        guard phase != .writing else { return }
        reset?.cancel()
        phase = .writing
        let report = snapshot()
        if let directory {
            write(report, directory: directory, chosenFile: nil)
        } else {
            // An app moved outside the checkout has no known local reports folder.
            let panel = NSSavePanel()
            panel.nameFieldStringValue = SessionReport.filename()
            panel.canCreateDirectories = true
            panel.begin { [weak self] response in
                guard let self else { return }
                guard response == .OK, let file = panel.url else {
                    self.phase = .ready
                    return
                }
                self.write(report, directory: nil, chosenFile: file)
            }
        }
    }
    private func write(_ report: SessionSnapshot, directory: URL?, chosenFile: URL?) {
        Task { [weak self, environment] in
            let ok = await Task.detached(priority: .utility) {
                do {
                    let machine = environment()
                    if let directory {
                        _ = try SessionReport.save(report, environment: machine, directory: directory)
                    } else if let chosenFile {
                        let bytes = Data(SessionReport.markdown(report, environment: machine).utf8)
                        try bytes.write(to: chosenFile, options: .atomic)
                    } else {
                        return false
                    }
                    return true
                } catch { return false }
            }.value
            guard let self else { return }
            phase = ok ? .saved : .failed
            reset = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.phase = .ready
            }
        }
    }
}

public struct ReportButton: View {
    @ObservedObject private var reports: SessionReports
    public init(_ reports: SessionReports) { self.reports = reports }
    public var body: some View {
        Button(action: reports.export) {
            switch reports.phase {
            case .ready: HStack(spacing: 6) { Image(systemName: "doc.text"); Text("Report") }.fixedSize()
            case .writing: HStack(spacing: 6) { Image(systemName: "ellipsis"); Text("Saving") }.fixedSize()
            case .saved: HStack(spacing: 6) { Image(systemName: "checkmark.circle"); Text("Saved") }.fixedSize()
            case .failed: HStack(spacing: 6) { Image(systemName: "exclamationmark.triangle"); Text("Retry") }.fixedSize()
            }
        }.disabled(reports.phase == .writing)
            .help(reports.hint).accessibilityLabel("Export Session Report").accessibilityValue(reports.hint)
    }
}
public struct ReportMenuItem: View {
    @ObservedObject private var reports: SessionReports
    public init(_ reports: SessionReports) { self.reports = reports }
    public var body: some View {
        Button("Export Session Report", action: reports.export)
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(reports.phase == .writing)
    }
}
#endif
