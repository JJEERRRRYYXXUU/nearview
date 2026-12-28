#if canImport(Testing)
@testable import ClientCore
@testable import HostCore
import AVFoundation
import CoreMedia
import TransportCore
import Verification
import Foundation
import MediaCore
import SharedProtocol
import Testing

extension VerificationTests {
    @Test func audioSnapshotsUseIndependentClocks() throws {
        let host = try Trace()
        let metrics = SessionMetrics()
        let viewer = try Trace(metrics: metrics)
        host.mark(.audioCapture, 1)
        host.mark(.audioEncode, 1)
        viewer.features.receive(try FeatureStatistics(wire: host.features.local().wire))
        // A second block reaches the decoder before the next counter probe.
        host.mark(.audioCapture, 2)
        host.mark(.audioEncode, 2)
        viewer.mark(.audioDecode, 1)
        viewer.mark(.audioDecode, 2)
        viewer.mark(.audioDepth, count: 20)
        let reading = metrics.snapshot(for: .viewer)
        #expect(reading.features.audioHostReading.contains("Last host report · 1 in · 1 enc"))
        #expect(reading.features.audioViewerReading == "Here · 2 dec · 20 ms buffer")
        #expect(reading.features.audioDrops == 0)
        let environment = ReportEnvironment(
            version: .init(majorVersion: 14, minorVersion: 0, patchVersion: 0),
            brand: "", screenRecording: false, accessibility: false, thermal: .nominal)
        let report = SessionReport.markdown(reading, environment: environment)
        #expect(report.contains("sampled separately") && report.contains("Drop observations 0"))
        viewer.features.receive(try FeatureStatistics(wire: host.features.local().wire))
        #expect(metrics.snapshot(for: .viewer).features.encoded == 2)
    }

    @Test func independentAudioStream() throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec()
        let tx = try Trace(retain: 5000)
        let rx = try Trace(retain: 5000)
        let host = try Publisher(
            source: ToneSource(video: SyntheticFrameSource(spec, trace: tx)),
            spec: spec, lan: .loopbackOnly, port: 0, identity: a, peer: b.pin, trace: tx)
        let port = Locked<UInt16?>(nil)
        let ready = DispatchSemaphore(value: 0)
        host.onListening = { value in
            port.withLock { $0 = value }
            ready.signal()
        }
        host.start()
        defer { host.stop() }
        try #require(ready.wait(timeout: .now() + 4) == .success)
        let viewer = try Receiver(
            host: LAN.loopbackOnly.address, port: #require(port.snapshot),
            identity: b, peer: a.pin, trace: rx, deviceAudio: false)
        let done = DispatchSemaphore(value: 0)
        let stats = Locked((heard: 0, delays: [Double](), blocked: 0))
        let audio = try #require(viewer.audio)
        let stall = Locked(false)
        let audioStall = Locked(false)
        let videoDuringStall = Locked(0)
        viewer.onFrame = { _ in
            if audioStall.snapshot { videoDuringStall.withLock { $0 += 1 } }
            if rx.total(.decoded) == 12 {
                stall.withLock { $0 = true }
                Thread.sleep(forTimeInterval: 0.12)
                stall.withLock { $0 = false }
            }
        }
        audio.onDecoded = { packet, pcm in
            let delay = Double(Mono.ns - packet.timestamp) / 1e6
            if packet.sequence >= 75 && stats.snapshot.delays.count == 75 {
                audioStall.withLock { $0 = true }
                Thread.sleep(forTimeInterval: 0.12)
                audioStall.withLock { $0 = false }
            }
            let energy = pcm.interleaved.reduce(0.0) { $0 + Double($1 * $1) }
            stats.withLock { value in
                if stall.snapshot { value.blocked += 1 }
                if energy > 2 { value.heard += 1 }
                value.delays.append(delay)
                if value.delays.count == 120 { done.signal() }
            }
        }
        viewer.start()
        defer { viewer.stop() }
        let result = done.wait(timeout: .now() + 6)
        #expect(host.negotiated.contains(.audioOpusV1) && viewer.negotiated == host.negotiated)
        #expect(tx.total(.audioCapture) >= 120 && tx.total(.audioEncode) >= 120)
        #expect(rx.total(.audioReceive) >= 120)
        try #require(result == .success)
        let recorded = stats.snapshot
        #expect(recorded.heard >= 115 && rx.total(.decoded) >= 30)
        #expect(recorded.blocked >= 3)
        #expect(videoDuringStall.snapshot >= 2)
        #expect(audio.buffer.depthMS <= 60 && rx.total(.audioDrop) > 0)
        let ordered = recorded.delays.sorted()
        print(
            "Opus marker → decode \(ordered.count) packets, median \(ordered[59]) ms p95 \(ordered[113]) ms. During video stall \(recorded.blocked)"
        )
        viewer.stop()
        #expect(audio.buffer.depthMS == 0)
    }

    @Test func captureQueueCatchesUp() throws {
        var backlog = AudioBacklog()
        let block = try StereoBlock([Float](repeating: 0.1, count: 960), timestamp: 1)
        for id: UInt64 in 1...5 {
            let receipt = backlog.append((id, block))
            #expect(receipt.schedule == (id == 1))
            #expect(receipt.discarded == (id == 5 ? 3 : 0))
        }
        #expect(backlog.next()?.sequence == 4)
        #expect(backlog.next()?.sequence == 5)
        #expect(backlog.next() == nil)
        #expect(backlog.append((6, block)).schedule)
    }

    @Test func batchedCaptureOverQUIC() throws {
        final class Source: AudioFrameSource {
            let video: SyntheticFrameSource
            let sink = Locked<((StereoBlock) -> Void)?>(nil)
            var cursor: FrameCursor { video.cursor }
            init(_ video: SyntheticFrameSource) { self.video = video }
            func setAudioSink(_ send: ((StereoBlock) -> Void)?) { sink.withLock { $0 = send } }
            func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
                try await video.start(deliver: deliver, failure: failure)
            }
            func stop() async { await video.stop() }
        }
        let tx = try Trace()
        let rx = try Trace()
        let spec = try VideoSpec()
        let source = try Source(SyntheticFrameSource(spec, trace: tx))
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let host = try Publisher(
            source: source, spec: spec, lan: .loopbackOnly, port: 0, identity: a, peer: b.pin, trace: tx)
        let port = Locked<UInt16?>(nil)
        let ready = DispatchSemaphore(value: 0)
        host.onListening = { value in
            port.withLock { $0 = value }
            ready.signal()
        }
        host.start()
        defer { host.stop() }
        try #require(ready.wait(timeout: .now() + 4) == .success)
        let viewer = try Receiver(
            host: LAN.loopbackOnly.address, port: #require(port.snapshot),
            identity: b, peer: a.pin, trace: rx, deviceAudio: false)
        viewer.audio?.set(muted: true, volume: 1)
        viewer.start()
        defer { viewer.stop() }
        let samples = [Float](repeating: 0.15, count: 960)
        let deadline = Mono.ns + 4_000_000_000
        while tx.total(.audioCapture) == 0 && Mono.ns < deadline {
            source.sink.snapshot?(try StereoBlock(samples, timestamp: Mono.ns))
            Thread.sleep(forTimeInterval: 0.01)
        }
        try #require(tx.total(.audioCapture) == 1)
        let send = try #require(source.sink.snapshot)
        // A single capture callback may complete several codec blocks in one pass.
        for _ in 0..<8 {
            Thread.sleep(forTimeInterval: 0.03)
            let now = Mono.ns
            for offset: UInt64 in [20_000_000, 10_000_000, 0] {
                send(try StereoBlock(samples, timestamp: now - offset))
            }
        }
        let until = Mono.ns + 1_000_000_000
        while rx.total(.audioDecode) < 25 && Mono.ns < until { Thread.sleep(forTimeInterval: 0.005) }
        #expect(tx.total(.audioCapture) == 25)
        #expect(tx.total(.audioEncode) == 25)
        #expect(rx.total(.audioDecode) == 25)
        #expect(tx.total(.audioDrop) == 0 && rx.total(.audioDrop) == 0)

        // Simulate the optional screen-audio output failing after the live
        // stream has started. Only its independent connection must close.
        tx.mark(.audioUnavailable)
        let timeout = Mono.ns + 3_000_000_000
        while viewer.audio?.available == true && Mono.ns < timeout { Thread.sleep(forTimeInterval: 0.01) }
        try #require(viewer.audio?.available == false && rx.features.snapshot(for: .viewer).audioUnavailable)
        let frames = rx.total(.decoded)
        while rx.total(.decoded) < frames + 10 && Mono.ns < timeout { Thread.sleep(forTimeInterval: 0.01) }
        #expect(viewer.active && rx.total(.decoded) >= frames + 10)
    }

    /// Feed the same CMSampleBuffer layouts used by the screen audio output.
    /// No operating-system capture or microphone access is involved.
    @Test func screenAudioAssembly() throws {
        func sample(_ n: Int, interleaved: Bool, rate: Double = 48_000, value: Float) throws -> CMSampleBuffer {
            let format = try #require(
                AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: rate,
                    channels: 2, interleaved: interleaved))
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)))
            pcm.frameLength = AVAudioFrameCount(n)
            let channels = try #require(pcm.floatChannelData)
            for i in 0..<n {
                channels[0][i * pcm.stride] = value
                channels[1][i * pcm.stride] = -value
            }
            var result: CMSampleBuffer?
            var timing = CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
            let status = CMSampleBufferCreate(
                allocator: kCFAllocatorDefault, dataBuffer: nil,
                dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
                sampleCount: n, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result)
            try #require(status == noErr)
            let sample = try #require(result)
            let copy = CMSampleBufferSetDataBufferFromAudioBufferList(
                sample,
                blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: 0, bufferList: pcm.audioBufferList)
            try #require(copy == noErr)
            try #require(CMSampleBufferSetDataReady(sample) == noErr)
            return sample
        }
        for packed in [true, false] {
            var assembler = AudioCapture()
            var blocks = [StereoBlock]()
            try assembler.consume(sample(128, interleaved: packed, value: 0.25)) { blocks.append($0) }
            #expect(blocks.isEmpty)
            try assembler.consume(sample(832, interleaved: packed, value: 0.5)) { blocks.append($0) }
            try #require(blocks.count == 2)
            #expect(blocks[1].timestamp > blocks[0].timestamp)
            let samples = blocks.flatMap(\.interleaved)
            for i in 0..<960 {
                let expected: Float = i < 128 ? 0.25 : 0.5
                guard samples[2 * i] == expected, samples[2 * i + 1] == -expected else {
                    Issue.record("Unexpected stereo channel or sample at frame \(i)")
                    return
                }
            }
            let unsupported = try sample(480, interleaved: packed, rate: 44_100, value: 0)
            #expect(throws: Fault.format) { try assembler.consume(unsupported) { _ in } }
            let trace = try Trace()
            let good = try sample(240, interleaved: packed, value: 0.1)
            func accept(_ sample: CMSampleBuffer) -> Bool {
                assembler.accept(sample, trace: trace) { _ in Issue.record("Joined discontiguous audio") }
            }
            #expect(accept(good))
            #expect(accept(unsupported) && accept(unsupported))
            #expect(accept(good))
            #expect(accept(unsupported) && accept(unsupported))
            #expect(trace.total(.audioUnavailable) == 0)
            #expect(!accept(unsupported))
            #expect(trace.total(.audioUnavailable) == 1 && trace.total(.audioDrop) == 5)
        }
    }

    @Test func nativeOfflineAudioOutput() throws {
        let playback = try AudioPlayback(trace: Trace(), useDevice: false)
        let player = try playback.makeEngine()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let result = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        try player.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 480)
        try player.start()
        defer {
            player.stop()
            playback.close()
        }
        let converter = try OpusCodec(.encode)
        let signal = (0..<480).flatMap { i -> [Float] in
            let phase = Double(i) * 2 * .pi / 48_000
            return [Float(sin(phase * 1_000) * 0.5), Float(sin(phase * 500) * 0.25)]
        }
        func deliver(_ id: UInt64) throws {
            let block = try StereoBlock(signal, timestamp: id * OpusPacket.durationNS)
            try playback.receive(converter.encode(block, sequence: id), now: block.timestamp)
        }
        func peak() throws -> (Float, Float) {
            let status = try player.renderOffline(480, to: result)
            try #require(status == .success && result.frameLength == 480)
            let channels = try #require(result.floatChannelData)
            func maximum(_ channel: Int) -> Float {
                (0..<480).map { abs(channels[channel][$0]) }.max() ?? 0
            }
            return (maximum(0), maximum(1))
        }
        for id in UInt64(1)...5 { try deliver(id) }
        _ = try peak()
        let loud = try peak()
        #expect(loud.0 > 0.35 && loud.1 > 0.14 && loud.0 > loud.1)
        playback.set(muted: false, volume: 0.25)
        let soft = try peak()
        #expect(soft.0 > 0.05 && soft.0 < loud.0 * 0.4 && soft.1 < loud.1 * 0.4)
        playback.set(muted: true, volume: 1)
        try deliver(6)
        let quiet = try peak()
        #expect(quiet.0 == 0 && quiet.1 == 0 && playback.buffer.depthMS == 0)
        playback.set(muted: false, volume: 1)
        try deliver(7)
        try deliver(8)
        #expect(try peak().0 > 0.25)
        playback.close()
        #expect(try peak().0 == 0)
    }

    @Test func boundedJitterAndMute() throws {
        let buffer = AudioJitterBuffer()
        let block = try StereoBlock(Array(repeating: 0.5, count: 960), timestamp: 1)
        func render(_ n: Int) -> Float {
            var a = [Float](repeating: 1, count: n)
            var b = a
            _ = a.withUnsafeMutableBufferPointer { left in
                b.withUnsafeMutableBufferPointer { right in buffer.render(left: left, right: right) }
            }
            #expect(a == b)
            return a.max() ?? -1
        }
        buffer.push(block)
        #expect(render(200) == 0)
        buffer.push(block)
        buffer.set(muted: false, volume: 0.5)
        #expect(render(300) == 0.25)
        var drops = 0
        for _ in 0..<500 {
            drops += buffer.push(block)
            #expect(buffer.depthMS <= 60)
        }
        #expect(drops > 480)
        buffer.set(muted: true, volume: 1)
        buffer.push(block)
        #expect(buffer.depthMS == 0 && render(4096) == 0)
        buffer.set(muted: false, volume: 2)
        buffer.push(block)
        buffer.push(block)
        #expect(render(2400) == 0.5 && render(480) == 0)
        buffer.close()
        buffer.push(block)
        #expect(render(480) == 0)
    }

    @Test func missingAndDelayedOpus() throws {
        let trace = try Trace()
        let player = try AudioPlayback(trace: trace, useDevice: false)
        let codec = try OpusCodec(.encode)
        for i in [1, 2, 8, 9, 10, 11] {
            let ts = UInt64(i) * OpusPacket.durationNS
            let packet = try codec.encode(
                StereoBlock(Array(repeating: 0.1, count: 960), timestamp: ts), sequence: UInt64(i))
            try player.receive(packet, now: ts + (i == 9 ? 1_000_000_000 : 10))
        }
        #expect(trace.total(.audioDrop) == 2)
        #expect(trace.total(.audioDecode) == 5)
        #expect(player.buffer.depthMS <= 60)
    }

    @Test func silenceDoesNotReplayStalePCM() throws {
        let player = try AudioPlayback(trace: Trace(), useDevice: false)
        let codec = try OpusCodec(.encode)
        let pcm = [Float](repeating: 0.1, count: 960)
        for (index, stamp) in [UInt64(10_000_000), 4_000_000_000, 4_010_000_000].enumerated() {
            let packet = try codec.encode(StereoBlock(pcm, timestamp: stamp), sequence: UInt64(index + 1))
            try player.receive(packet, now: stamp + 5)
            #expect(player.buffer.depthMS == (index == 2 ? 20 : 10))
        }
        var l = [Float](repeating: 0, count: 480)
        var r = l
        let first = l.withUnsafeMutableBufferPointer { left in
            r.withUnsafeMutableBufferPointer { right in player.buffer.render(left: left, right: right) }
        }
        #expect(first == 4_000_000_000)
    }

    @Test func audioBurstAndPathDelayRecovery() throws {
        let trace = try Trace()
        let player = try AudioPlayback(trace: trace, useDevice: false)
        let encoder = try OpusCodec(.encode)
        let pcm = [Float](repeating: 0.125, count: 960)
        // Start normally, drain a delayed burst, then see a persistent
        // 200 ms path increase at a steady 10 ms cadence.
        for i in UInt64(1)...55 {
            let ts = i * OpusPacket.durationNS
            let now = i < 5 ? ts : (i < 30 ? 500_000_000 : ts + 200_000_000)
            let packet = try encoder.encode(StereoBlock(pcm, timestamp: ts), sequence: i)
            try player.receive(packet, now: now)
            if i == 30 { #expect(trace.total(.audioDecode) == 4) }
        }
        #expect(trace.total(.audioDecode) >= 22)
        #expect(player.buffer.depthMS <= 60)
    }

    @Test func nativeStereoOpus() throws {
        let encoder = try OpusCodec(.encode)
        let decoder = try OpusCodec(.decode)
        var left = 0.0
        var right = 0.0
        for sequence in 1...50 {
            var samples = [Float]()
            for i in 0..<480 {
                samples.append(Float(0.3 * sin(2 * .pi * 1_000 * Double(i) / 48_000)))
                samples.append(0)
            }
            let source = try StereoBlock(samples, timestamp: UInt64(sequence) * OpusPacket.durationNS)
            let coded = try encoder.encode(source, sequence: UInt64(sequence))
            var framer = Framer()
            let packets = try framer.push(coded.packet(session: 1).encoded)
            let parsed = try OpusPacket(#require(packets.first))
            #expect(parsed == coded)
            let decoded = try decoder.decode(parsed)
            #expect(decoded.timestamp == source.timestamp)
            for n in stride(from: 0, to: decoded.interleaved.count, by: 2) {
                left += Double(abs(decoded.interleaved[n]))
                right += Double(abs(decoded.interleaved[n + 1]))
            }
        }
        #expect(left > 2000 && left > right * 4)
        #expect(throws: Fault.bounds) { try StereoBlock([0], timestamp: 1) }
        #expect(throws: Fault.bounds) { try OpusPacket(sequence: 1, timestamp: 1, data: Data(count: 1276)) }
    }
}
#endif
