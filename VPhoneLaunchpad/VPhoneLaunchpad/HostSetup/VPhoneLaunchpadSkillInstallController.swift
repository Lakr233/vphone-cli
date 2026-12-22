import AppKit
import VPhoneInterfaceKit

/// Hands the vphone skill to the user's own coding agent. Agents keep skills in
/// different places, so Launchpad installs nothing itself: it shows a prompt
/// that names the skill folder inside this app, and the agent copies it.
final class VPhoneLaunchpadSkillInstallController: VPhoneSheetController {
    init() {
        super.init(title: String(localized: "Install Skill"), width: VPhoneLaunchpadSheetSize.width)
    }

    /// The skill folder the build copies into Contents/Resources/Skills.
    static var skillURL: URL? {
        let url = Bundle.main.resourceURL?
            .appendingPathComponent("Skills", isDirectory: true)
            .appendingPathComponent("vphone-guest-control", isDirectory: true)
        guard let url, FileManager.default.fileExists(atPath: url.appendingPathComponent("SKILL.md").path) else {
            return nil
        }
        return url
    }

    private let prompt = VPhoneLaunchpadSkillInstallController.skillURL.map { url in
        """
        Install the vphone skill so you can use it in later sessions.

        The skill is the folder:
        \(url.path)

        Read SKILL.md there, then copy the whole folder, with its references/ folder beside SKILL.md, into the place where you load skills from. Check that place for your own agent first, and ask me if you are not sure. Do not change anything inside the app bundle.
        """
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 12, insets: NSEdgeInsets(all: 16), [])
        content.addFullWidth(VPhoneLabel.wrapping(
            String(localized: "Give this to your coding agent, such as Claude Code, Codex or Grok. It reads the vphone skill from this Mac and installs it where that agent expects skills."),
            .secondary,
        ))
        if let prompt {
            content.addFullWidth(VPhoneLaunchpadPromptView(prompt))
        } else {
            content.addFullWidth(VPhoneLabel.wrapping(
                String(localized: "This copy of Launchpad does not contain the skill."),
                .secondary,
            ))
            content.addFullWidth(VPhoneSpacer())
        }
        showInFinderButton.isEnabled = prompt != nil
        copyButton.isEnabled = prompt != nil
        install(
            content: content,
            accessory: [showInFinderButton],
            actions: [
                copyButton,
                VPhoneButton(String(localized: "Done")) { [weak self] in self?.dismissSheet() }.asDefault(),
            ],
        )
        view.height(460)
    }

    private let showInFinderButton = VPhoneButton(String(localized: "Show in Finder")) {
        if let url = VPhoneLaunchpadSkillInstallController.skillURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private lazy var copyButton = VPhoneButton(String(localized: "Copy Prompt")) { [weak self] in self?.copyPrompt() }

    private func copyPrompt() {
        guard let prompt else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        copyButton.title = String(localized: "Copied")
    }
}

// MARK: - Prompt

/// The prompt in a rounded box, which scrolls and can be selected.
private final class VPhoneLaunchpadPromptView: NSView {
    init(_ prompt: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        // A label, not a text view, which would take the keyboard when the
        // sheet opens and keep Return from Done.
        let label = VPhoneLabel.wrapping(prompt, .mono(NSFont.systemFontSize - 1), selectable: true)
        embed(NSScrollView.vertical(label, insets: NSEdgeInsets(all: 12)))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override func updateLayer() {
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.quinaryLabelColor.cgColor
        }
    }
}
