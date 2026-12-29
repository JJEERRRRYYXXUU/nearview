import Foundation
import MediaCore
import SharedProtocol
import Verification

@main struct CLI {
    static let help = """
        Usage: nearview-lab <command> [value] [options]

          media [frames] [preset] [--full] [--fast] [--allow-software]
          companion [frames] [--silent] [--hevc]   synthetic audio, video, text and idle
          network [frames]             authenticated loopback and refusal tests
          target [--check]             manual click target, --check closes after a local self-test
          pipeline | render | viewport | input | privacy | revoke | quality
          wifi-source                  isolated synthetic LAN source for Scripts/device.py
          phone-source [--hevc] [--companion]   disposable loopback source for Scripts/simulator.py
          interact [events]            mock input to decoded synthetic markers
          present [odd event count]    synthetic Mac window and drawable timing
              [--paced | --metal-link] [--double | --triple] [--sync | --nosync] [--low-latency] [--zero-delay] [--speed] [--on-change] [--refresh] [--after-first-frame] [--session-metrics] [--toggle-sync]
              [--cover | --pressure]   intentional interruptions, excluded from timing results
          bench [frames] [--smoke] [--resume]   encoder and transport comparison
          wan                          deterministic cellular and step response
          faults [seconds]             deterministic accelerated replay
          impaired [frames] [--protected]      real loopback with modeled loss
          soak [seconds]               real-time hardware and offscreen Metal endurance

        Presets: h264_realtime, h264_low_latency, hevc_realtime, hevc_low_latency
        Outputs go to .build in the current project. No live capture or OS input is used.
        """
    @MainActor static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard let command = args.first, !["-h", "--help", "help"].contains(command) else {
                print(help)
                return
            }
            let options = Set(args.dropFirst().filter { $0.hasPrefix("--") })
            let argsOnly = args.dropFirst().filter { !$0.hasPrefix("--") }
            let accepted: [String: Set<String>] = [
                "target": ["--check"], "phone-source": ["--hevc", "--companion"], "bench": ["--smoke", "--resume"],
                "companion": ["--hevc", "--silent"],
                "media": ["--full", "--fast", "--allow-software"],
                "present": [
                    "--paced", "--cover", "--pressure", "--double", "--triple", "--sync", "--nosync", "--low-latency",
                    "--zero-delay", "--speed", "--on-change", "--refresh", "--metal-link", "--after-first-frame",
                    "--session-metrics", "--toggle-sync",
                ], "impaired": ["--protected"],
            ]
            guard options.isSubset(of: accepted[command] ?? []) else { throw CheckError(help) }
            let numeric = [
                "companion", "soak", "impaired", "faults", "present", "bench", "interact", "network", "media",
            ].contains(
                command)
            guard argsOnly.count <= (command == "media" ? 2 : (numeric ? 1 : 0)) else { throw CheckError(help) }
            func number(_ fallback: Int) throws -> Int {
                guard let s = argsOnly.first else { return fallback }
                guard let n = Int(s), n > 0 else { throw Fault.bounds }
                return n
            }
            try FileManager.default.createDirectory(atPath: ".build", withIntermediateDirectories: true)
            switch command {
            case "companion":
                try CompanionChecks.run(
                    frames: number(180), audio: !options.contains("--silent"),
                    hevc: options.contains("--hevc"), save: true)
            case "target": try BenchmarkWindow.standalone(check: options.contains("--check"))
            case "soak": try Endurance.run(seconds: number(600))
            case "privacy": try PrivacyChecks.run()
            case "revoke": try InteractiveLab(trace: Trace()).exercise(events: 9, revokeDevice: true)
            case "impaired":
                try ImpairedLoop.run(frames: number(600), save: true, protected: options.contains("--protected"))
            case "wan": try WANChecks.save()
            case "faults": try ImpairmentChecks.run(seconds: number(600), save: true)
            case "quality":
                let result = try QualityChecks.test()
                let summary = ["psnrDB": result.psnrDB, "edgeMAE": result.edgeMAE, "ssim": result.ssim]
                print(String(decoding: try JSONEncoder().encode(summary), as: UTF8.self))
            case "present": try PresentationLab.run(events: number(101), options: options)
            case "bench":
                try Matrix.run(
                    frames: number(180), smoke: options.contains("--smoke"), resume: options.contains("--resume"))
            case "interact":
                let count = try number(101)
                guard (2...10000).contains(count) else { throw Fault.bounds }
                let trace = try Trace(file: URL(fileURLWithPath: ".build/interactive.jsonl"))
                try InteractiveLab(trace: trace).exercise(events: count)
            case "input": try InputChecks.run()
            case "viewport": try ViewportChecks.run()
            case "pipeline": try PipelineChecks.run()
            case "wifi-source": try WiFiSource.run()
            case "phone-source":
                try PhoneSource.run(hevc: options.contains("--hevc"), companion: options.contains("--companion"))
            case "render": try RenderChecks.run()
            case "network":
                try NetworkChecks.enrollment()
                try NetworkChecks.outbox()
                try NetworkChecks.loopback(frames: number(60))
            case "media":
                let count = try number(120)
                guard (2...36000).contains(count) else { throw Fault.bounds }
                var requested = MediaPreset.allCases
                if let label = argsOnly.dropFirst().first {
                    guard let preset = MediaPreset(rawValue: label) else { throw CheckError(help) }
                    requested = [preset]
                }
                try MediaChecks.buffering()
                let full = options.contains("--full")
                let hardware = !options.contains("--allow-software")
                var verified = Set<String>()
                func run(_ preset: MediaPreset) throws {
                    let url = URL(fileURLWithPath: ".build/\(preset.rawValue)\(full ? "-full":"").jsonl")
                    try MediaChecks.roundTrip(
                        VideoSpec(preset: preset, fullRange: full), frames: count, trace: Trace(file: url),
                        hardware: hardware, paced: !options.contains("--fast"))
                    verified.insert(preset.rawValue)
                }
                for preset in requested {
                    if preset != .h264Realtime {
                        let spec = try VideoSpec(preset: preset, fullRange: full)
                        do { _ = try VideoEncoder(spec, hardwareRequired: hardware) } catch {
                            print(
                                "Encoder creation unavailable for \(preset.rawValue) (\(error)). Checking h264_realtime."
                            )
                            if !verified.contains(MediaPreset.h264Realtime.rawValue) { try run(.h264Realtime) }
                            continue
                        }
                    }
                    // A validation or decode failure after creation is a test failure, never a fallback.
                    try run(preset)
                }
            default: throw CheckError(help)
            }
        } catch {
            fputs("FAIL \(error)\n", stderr)
            exit(1)
        }
    }
}
