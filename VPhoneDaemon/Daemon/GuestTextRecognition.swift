import Foundation
import IcliKit

// MARK: - Text Recognition

/// Why accurate text recognition does not work in this guest.
///
/// Vision reports only a number ("CRImageReaderError error 6"). An install that
/// found no way to make it work leaves the reason in the guest, and that is what
/// `ui.ocr` and `ui.describe` answer with. `VPhoneDaemon/Tests/run-logic-tests.sh`
/// builds this file on the Mac.
enum GuestTextRecognition {
    /// Written by `CustomFirmwareTextRecognitionModels` on the host.
    static let recordPath = "/usr/share/vphone/TextRecognitionModels.plist"
    static let recordKey = "LeftOut"

    static func recordedReason(in record: Data?) -> String? {
        guard let record, let root = try? PropertyListSerialization.propertyList(from: record, format: nil) as? [String: Any],
              let reason = root[recordKey] as? String, !reason.isEmpty
        else { return nil }
        return "Accurate text recognition is unavailable in this guest: \(reason)"
    }

    /// Runs a recognition. One that fails is reported with the recorded reason.
    static func explained<T>(
        record: @autoclosure () -> Data? = FileManager.default.contents(atPath: recordPath), _ recognize: () throws -> T,
    ) throws -> T {
        do {
            return try recognize()
        } catch let IcliError.unavailable(message) {
            throw IcliError.unavailable(recordedReason(in: record()) ?? message)
        }
    }

    /// The same for the error `describeScreen` puts in its `ocr` field.
    static func explained(
        payload: [String: Any], record: @autoclosure () -> Data? = FileManager.default.contents(atPath: recordPath),
    ) -> [String: Any] {
        guard payload["error"] as? String == IcliError.unavailable("").code, let reason = recordedReason(in: record()) else { return payload }
        return payload.merging(["message": reason]) { $1 }
    }
}
