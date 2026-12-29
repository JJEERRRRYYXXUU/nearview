import Foundation
import SharedProtocol
import TransportCore

/// Lives only in the current process. A return is bound to the exact host,
/// local identity, original endpoint and attended sharing interval. It never
/// restores a grant, clipboard consent, decoded frame or input action.
public struct ViewerReturn: Sendable {
    public struct Endpoint: Equatable, Sendable {
        public let address: String, port: UInt16
        public let viewer: Fingerprint, host: Fingerprint
        public init(address: String, port: UInt16, viewer: Fingerprint, host: Fingerprint) {
            self.address = address
            self.port = port
            self.viewer = viewer
            self.host = host
        }
    }
    public private(set) var endpoint: Endpoint?
    public private(set) var generation: UInt64?
    public private(set) var paused = false
    private var failures = 0
    public init() {}
    public mutating func connected(_ endpoint: Endpoint, generation: UInt64?) {
        self = Self()
        guard let generation, generation != 0 else { return }
        self.endpoint = endpoint
        self.generation = generation
    }
    public mutating func cancel() { self = Self() }
    public mutating func suspend() {
        paused = endpoint != nil
        failures = 0
    }
    /// Both UIKit and SwiftUI may notify us more than once.
    public mutating func resume() -> Endpoint? {
        guard paused else { return nil }
        paused = false
        return endpoint
    }
    /// The first transport failure reconnects immediately. Bound retries so
    /// an unreachable or stopped Mac cannot leave an endless connection loop.
    public mutating func retryDelayMS(for failure: Fault) -> Int? {
        guard !paused, endpoint != nil else { return nil }
        let delays = [0, 250, 500, 1_000, 2_000, 3_000, 4_000, 5_000, 5_000, 5_000]
        guard [.closed, .transport, .timeout].contains(failure), failures < delays.count else {
            cancel()
            return nil
        }
        defer { failures += 1 }
        return delays[failures]
    }
}
