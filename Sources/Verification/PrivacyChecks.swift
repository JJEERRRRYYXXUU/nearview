import Foundation
import InputCore
import SharedProtocol
import TransportCore

public enum PrivacyChecks {
    public static func run() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(
            "nearview-test-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: path) }
        let channel = try Trace(file: path)
        let mock = MockInputInjector()
        let auth = try InputAuthority(session: 81_234_567_891, geometry: 42, injector: mock, trace: channel)
        let messages = RemoteController(session: auth.session, trace: channel) { p in
            auth.receive(p, now: Mono.ns, permitted: true)
        }
        messages.setGeometry(42)
        try messages.receive(auth.enableLocally(now: Mono.ns, permitted: true))
        let canary = "SYNTHETIC_秘密_9137" + "@invalid.example"
        try require(messages.submit(.text(canary)) && messages.submit(.key(82, true)), "canary delivery")
        auth.revoke(.stop, terminal: true)
        try require(mock.events == [.text(canary), .key(82, true), .key(82, false)], "mock did not receive canary")
        try channel.flush()
        let data = try Data(contentsOf: path)
        guard let content = String(data: data, encoding: .utf8), !content.contains(canary),
            !content.contains(String(auth.session))
        else { throw Fault.validation }
        let records = data.split(separator: 10)
        try require(records.count == 8, "wrong canary trace length")
        for line in records {
            let value = try JSONDecoder().decode(Sample.self, from: Data(line))
            let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            try require(
                Set(object?.keys.map { $0 } ?? []) == Set(["stage", "ns", "event"]), "input telemetry field escape")
            try require(value.event == 1 || value.event == 2, "input value recorded as ID")
        }
        print("Synthetic text and key canary reached mock only. Trace has 8 typed numeric input-stage records.")
    }
}
