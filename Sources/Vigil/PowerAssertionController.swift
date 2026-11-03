import Combine
import Foundation
import IOKit.pwr_mgt

public enum PowerAssertionFailure: Equatable, Sendable {
    case create(code: Int32)
    case rename(code: Int32)
    case release(code: Int32)

    public var displayLine: String {
        switch self {
        case .create(let code):
            return "Could not hold the Mac awake (IOKit error \(code))"
        case .rename(let code):
            return "Keeping the Mac awake, but could not update its reason (IOKit error \(code))"
        case .release(let code):
            return "Could not release Vigil's awake assertion (IOKit error \(code)); retrying"
        }
    }
}

@MainActor
public final class PowerAssertionController: ObservableObject {
    public struct Operations: @unchecked Sendable {
        public var create: (String) -> (code: Int32, id: IOPMAssertionID)
        public var rename: (IOPMAssertionID, String) -> Int32
        public var release: (IOPMAssertionID) -> Int32

        public init(
            create: @escaping (String) -> (code: Int32, id: IOPMAssertionID),
            rename: @escaping (IOPMAssertionID, String) -> Int32,
            release: @escaping (IOPMAssertionID) -> Int32
        ) {
            self.create = create
            self.rename = rename
            self.release = release
        }

        public static let live = Self(
            create: { name in
                var assertionID = IOPMAssertionID(0)
                let result = IOPMAssertionCreateWithName(
                    kIOPMAssertPreventUserIdleSystemSleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    name as CFString,
                    &assertionID
                )
                return (result, assertionID)
            },
            rename: { assertionID, name in
                IOPMAssertionSetProperty(
                    assertionID,
                    kIOPMAssertionNameKey as CFString,
                    name as CFString
                )
            },
            release: { assertionID in
                IOPMAssertionRelease(assertionID)
            }
        )
    }

    @Published public private(set) var assertionID: IOPMAssertionID?
    @Published public private(set) var assertionName: String?
    @Published public private(set) var failure: PowerAssertionFailure?

    private let operations: Operations
    nonisolated(unsafe) private var cleanupAssertionID: IOPMAssertionID?

    public init(operations: Operations = .live) {
        self.operations = operations
    }

    deinit {
        if let assertionID = cleanupAssertionID {
            _ = operations.release(assertionID)
        }
    }

    public func apply(_ decision: KeepAwakeDecision) {
        if decision.hold, let name = decision.assertionName {
            hold(named: name)
        } else {
            release()
        }
    }

    public func hold(named name: String) {
        if let assertionID {
            guard assertionName != name else {
                failure = nil
                return
            }
            let result = operations.rename(assertionID, name)
            guard result == kIOReturnSuccess else {
                failure = .rename(code: result)
                return
            }
            assertionName = name
            failure = nil
            return
        }

        let result = operations.create(name)
        guard result.code == kIOReturnSuccess else {
            failure = .create(code: result.code)
            return
        }
        assertionID = result.id
        cleanupAssertionID = result.id
        assertionName = name
        failure = nil
    }

    public func release() {
        guard let assertionID else {
            assertionName = nil
            failure = nil
            return
        }

        let result = operations.release(assertionID)
        guard result == kIOReturnSuccess else {
            failure = .release(code: result)
            return
        }

        self.assertionID = nil
        cleanupAssertionID = nil
        assertionName = nil
        failure = nil
    }
}
