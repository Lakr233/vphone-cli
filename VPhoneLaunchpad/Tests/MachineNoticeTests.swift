import Foundation

/// Which one thing the inspector says about a machine.
@main
struct MachineNoticeTests {
    typealias Result = VPhoneLaunchpadOperationEnd.Result
    typealias Notice = VPhoneLaunchpadMachineNotice

    static func expect(_ found: Notice?, _ expected: Notice?, _ message: String, line: Int = #line) {
        precondition(found == expected, "line \(line): \(message): \(String(describing: found))")
    }

    static func end(_ result: Result?, at second: TimeInterval) -> VPhoneLaunchpadOperationEnd? {
        result.map { VPhoneLaunchpadOperationEnd(date: Date(timeIntervalSince1970: second), result: $0) }
    }

    /// A creation that ended first, and a maintenance run after it.
    static func notice(
        _ creation: Result?,
        then maintenance: Result?,
        isDamaged: Bool = false,
        isConnected: Bool = false,
    ) -> Notice? {
        .current(
            isDamaged: isDamaged,
            isConnected: isConnected,
            creation: end(creation, at: 1),
            maintenance: end(maintenance, at: 2),
        )
    }

    static func main() {
        expect(notice(nil, then: nil), nil, "nothing happened")
        for result in Result.allCases {
            expect(notice(result, then: nil), .creation(result), "only a creation")
        }

        // The newest result counts, but what ends well does not end a creation
        // that stopped short: only its repair does, which leaves none.
        for creation in Result.allCases {
            for maintenance in Result.allCases where maintenance != .cancelled {
                let isUnfinished = creation == .failed || creation == .cancelled
                expect(
                    notice(creation, then: maintenance),
                    isUnfinished && maintenance != .failed ? .creation(creation) : .maintenance(maintenance),
                    "\(maintenance) after \(creation)",
                )
            }
        }
        let retried = Notice.current(
            isDamaged: false,
            isConnected: false,
            creation: end(.succeeded, at: 3),
            maintenance: end(.failed, at: 2),
        )
        expect(retried, .creation(.succeeded), "a creation finished after a failed repair")

        // Cancelled at the administrator password.
        expect(notice(nil, then: .cancelled), nil, "a cancelled run is no failure")
        expect(notice(.failed, then: .cancelled), .creation(.failed), "a cancelled repair repaired nothing")
        expect(notice(.succeeded, then: .cancelled), .creation(.succeeded), "a cancelled run after a creation")

        // Connected over USB.
        expect(notice(nil, then: nil, isConnected: true), .trust, "connected")
        expect(notice(.failed, then: .succeeded, isConnected: true), .creation(.failed), "it is still unfinished")
        expect(notice(nil, then: .succeeded, isConnected: true), .trust, "nothing is wrong")
        expect(notice(.succeeded, then: .warned, isConnected: true), .maintenance(.warned), "warnings come first")
        expect(notice(.succeeded, then: .failed, isConnected: true), .maintenance(.failed), "a failure comes first")

        for result in Result.allCases {
            expect(notice(result, then: result, isDamaged: true), .damaged, "what keeps it from starting comes first")
        }
        print("Machine notice tests passed")
    }
}
