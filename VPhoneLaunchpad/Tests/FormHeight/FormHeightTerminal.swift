import AppKit
import VPhoneCoreKit

/// Stands in for the Ghostty views, whose package these tests do not build.
final class VPhoneLaunchpadLogTerminalView: NSView {
    init(url _: URL) {
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

final class VPhoneLaunchpadSSHTerminalView: NSView {
    init(session _: VPhoneSSHRamdiskSession) {
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func reconnect() {}
    func stop() {}
}
