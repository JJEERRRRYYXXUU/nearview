import Foundation
import SharedProtocol
import TransportCore

private final class TransientRecords: EnrollmentStore {
    private let state = Locked([String: Data]())
    func read(_ name: String) throws -> Data? { state.withLock { $0[name] } }
    func save(_ data: Data, to name: String) throws {
        try state.withLock { records in
            guard records[name] == nil else { throw Fault.unauthorized }
            records[name] = data
        }
    }
    func update(_ data: Data, at name: String) throws {
        try state.withLock { records in
            guard records[name] != nil else { throw Fault.missing }
            records[name] = data
        }
    }
    func delete(_ name: String) throws { state.withLock { $0[name] = nil } }
}

extension DeviceIdentity {
    public static func ephemeral() throws -> Self { try Enrollment.inMemory().identity() }
}

extension Enrollment {
    static func inMemory() -> Enrollment { Enrollment(store: TransientRecords()) }
}
