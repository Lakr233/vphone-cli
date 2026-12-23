import Darwin
import Testing
@testable import VPhoneCoreKit

/// Checks that `body` refuses the machine `name` because this test process
/// holds one of its files.
///
/// The error can name other processes too. A child that another test starts at
/// the same moment is seen with every file this process has open until its
/// `exec` closes them, so comparing with exactly this process fails now and then.
func expectHeldByThisProcess(
    _ name: String,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ body: () throws -> some Any,
) {
    do {
        _ = try body()
        Issue.record("'\(name)' was not refused", sourceLocation: sourceLocation)
    } catch let VPhoneBundleActivityError.running(refused, holders) {
        #expect(refused == name, sourceLocation: sourceLocation)
        #expect(holders.map(\.pid).contains(getpid()), sourceLocation: sourceLocation)
    } catch {
        Issue.record(error, sourceLocation: sourceLocation)
    }
}
