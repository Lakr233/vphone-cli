import Foundation

// MARK: - Open in App Prompt

/// Nothing here needs the guest, so `VPhoneDaemon/Tests/run-logic-tests.sh`
/// builds this file on the Mac.
extension GuestAPI {
    /// True when LaunchServices registers `bundleID` as an Apple (System) app,
    /// which iOS never asks "Open in app?" about. A missing class, record or
    /// error counts as not exempt.
    static func isPromptExempt(_ bundleID: String) -> Bool {
        guard let cls = NSClassFromString("LSApplicationRecord"),
              let allocated = (cls as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue()
        else { return false }
        let selector = NSSelectorFromString("initWithBundleIdentifier:allowPlaceholder:error:")
        guard allocated.responds(to: selector) else { return false }
        // The initializer stores an autoreleased error, as Objective-C does for
        // every `NSError **`. An UnsafeMutablePointer would hand it to Swift as
        // owned: released once too often, it ends the process when the
        // autorelease pool drains, for any app that is not installed.
        typealias Init = @convention(c) (
            AnyObject, Selector, NSString, Bool, AutoreleasingUnsafeMutablePointer<NSError?>?
        ) -> Unmanaged<AnyObject>?
        let imp = unsafeBitCast(class_getMethodImplementation(type(of: allocated), selector), to: Init.self)
        var error: NSError?
        guard let record = imp(
            allocated, selector, bundleID as NSString, false, &error
        )?.takeRetainedValue() as? NSObject,
              error == nil
        else { return false }
        return record.value(forKey: "isAppleInternal") as? Bool ?? false
    }
}
