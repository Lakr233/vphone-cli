import AppKit

/// Stands in for the Ghostty view, whose package these tests do not build.
final class VPhoneLaunchpadLogTerminalView: NSView {
    init(url _: URL) {
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}
