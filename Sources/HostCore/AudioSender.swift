#if os(macOS)
import Foundation
import MediaCore
import SharedProtocol
import TransportCore

/// Preserve adjacent blocks from the same screen callback. On an encoder
/// overrun, retain the newest 20 ms rather than playing through the delay.
struct AudioBacklog {
    typealias Item = (sequence: UInt64, block: StereoBlock)
    private var pending = [Item]()
    private(set) var running = false
    mutating func append(_ item: Item) -> (schedule: Bool, discarded: Int) {
        let schedule = !running
        running = true
        let discarded = pending.count == 4 ? 3 : 0
        if discarded > 0 { pending.removeFirst(discarded) }
        pending.append(item)
        return (schedule, discarded)
    }
    mutating func next() -> Item? {
        guard !pending.isEmpty else {
            running = false
            return nil
        }
        return pending.removeFirst()
    }
}

final class AudioSender: @unchecked Sendable {
    private let codec: OpusCodec
    private let trace: Trace
    private struct State {
        var link: QUICLink?
        var sequence: UInt64 = 0, session: UInt64 = 0
        var closed = false
        var backlog = AudioBacklog()
    }
    private let state = Locked(State())
    private let queue = DispatchQueue(label: "nearview.audio.encode", qos: .userInitiated)
    init(trace: Trace) throws {
        self.trace = trace
        codec = try OpusCodec(.encode)
    }
    func accept(_ channel: QUICLink, session: UInt64) {
        channel.onPacket = { [weak self, weak channel] packet in
            guard let self, let channel, packet.session == session, packet.kind == .audioJoin,
                self.state.withLock({ s in
                    guard !s.closed && s.link == nil else { return false }
                    s.session = session
                    s.link = channel
                    return true
                })
            else { throw Fault.unauthorized }
        }
        channel.onClose = { [weak self] _ in
            guard let self, !self.state.snapshot.closed else { return }
            self.trace.mark(.audioUnavailable)
            self.close()
        }
        channel.start()
    }
    func capture(_ block: StereoBlock) {
        let schedule = state.withLock { s in
            guard !s.closed, s.link != nil else { return false }
            s.sequence += 1
            trace.mark(.audioCapture, s.sequence, at: block.timestamp)
            let result = s.backlog.append((s.sequence, block))
            if result.discarded > 0 { trace.mark(.audioDrop, count: result.discarded) }
            return result.schedule
        }
        if schedule { queue.async { [weak self] in self?.drain() } }
    }
    private func drain() {
        while let (link, session, item) = state.withLock({ s -> (QUICLink, UInt64, AudioBacklog.Item)? in
            guard !s.closed, let link = s.link, let item = s.backlog.next() else { return nil }
            return (link, s.session, item)
        }) {
            do {
                let sample = try codec.encode(item.block, sequence: item.sequence)
                trace.mark(.audioEncode, item.sequence)
                if try !link.send(sample.packet(session: session)) { trace.mark(.audioDrop, count: 1) }
            } catch {
                codec.reset()
                trace.mark(.audioDrop, count: 1)
            }
        }
    }
    func close() {
        let link = state.withLock { s -> QUICLink? in
            s.closed = true
            s.backlog = AudioBacklog()
            defer { s.link = nil }
            return s.link
        }
        link?.close()
    }
}
#endif
