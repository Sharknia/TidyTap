import AppKit

/// The single-window settings surface. Persistence and helper coordination are
/// provided by a coordinator through the delegate or closure hooks.
@MainActor
final class SettingsViewController: NSViewController {
    /// This is tall enough for the complete mouse card at normal display
    /// sizes. AppDelegate clamps it to the visible frame when necessary; the
    /// document then remains reachable through this controller's scroll view.
    static let contentSize = NSSize(width: 560, height: 760)

    enum RenderingMode {
        case native
        /// NSGlassEffectView and NSVisualEffectView require an ordered window
        /// to composite their backdrop. Offline snapshots use semantic system
        /// surfaces while preserving the production controller and hierarchy.
        case offscreenSemanticFallback
    }

    enum ControlIdentifier {
        static let keyboardGroup = "settings.keyboard.group"
        static let mouseGroup = "settings.mouse.group"
        static let generalGroup = "settings.general.group"
        static let mousePermissions = "settings.mouse.permissions"
        static let capsSwitch = "settings.caps.switch"
        static let finderCutPasteSwitch = "settings.finderCutPaste.switch"
        static let clipboardSyncSwitch = "settings.clipboardHistory.iCloud"
        static let clipboardHistorySwitch = "settings.clipboardHistory.switch"
        static let clipboardOptions = "settings.clipboardHistory.options"
        static let clipboardShortcutButton = "settings.clipboardHistory.shortcut"
        static let clipboardPasteStyle = "settings.clipboardHistory.pasteStyle"
        static let clipboardClearHistory = "settings.clipboardHistory.clear"
        static let wheelSwitch = "settings.wheel.switch"
        static let wheelStepSwitch = "settings.wheelStep.switch"
        static let wheelStepSlider = "settings.wheelStep.slider"
        static let wheelStepValue = "settings.wheelStep.value"
        static let sideSwitch = "settings.side.switch"
        static let loginSwitch = "settings.login.switch"
        static let accessibilityPermission = "settings.permission.accessibility"
    }

    weak var delegate: SettingsViewControllerDelegate?
    var onSettingsChange: ((TidyTapSettings) -> Void)?
    var onPermissionSettingsRequest: ((TidyTapPermission) -> Void)?
    var captureClipboardShortcut: (() -> TidyTapClipboardShortcut?)?
    var onICloudSyncChanged: ((Bool) -> Void)?
    var onRetryClipboardSync: (() -> Void)?
    var onClearClipboardHistory: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?

    private(set) var settings: TidyTapSettings
    private(set) var permissionState: TidyTapFeaturePermissionState
    private let appIcon: NSImage
    private let displayVersion: String
    private let renderingMode: RenderingMode
    private let localizationBundle: Bundle
    private let copy: SettingsViewCopy

    private let scrollView = NSScrollView()
    private let contentDocumentView = SettingsDocumentView()
    private let contentStack = NSStackView()
    private let statusMessage = NSTextField(wrappingLabelWithString: "")
    private let capsSwitch = NSSwitch()
    private let finderCutPasteSwitch = NSSwitch()
    private let clipboardSyncSwitch = NSSwitch()
    private let clipboardSyncStatus = NSTextField(wrappingLabelWithString: "")
    private let clipboardSyncRetry = NSButton()
    private var syncEnabled = false
    private var syncPauseNeedsRetry = false
    private var syncState: ClipboardSyncCoordinator.State = .off
    private let clipboardHistorySwitch = NSSwitch()
    private let clipboardShortcutButton = NSButton()
    private let clipboardPasteStyle = NSPopUpButton()
    private let clipboardClearHistoryButton = NSButton()
    private var clipboardOptionsRowView: NSView?
    private var clipboardOptionsSeparator: NSBox?
    private let wheelSwitch = NSSwitch()
    private let wheelStepSwitch = NSSwitch()
    private let wheelStepSlider = WheelStepSlider()
    private let wheelStepValue = NSTextField(labelWithString: "")
    private let sideSwitch = NSSwitch()
    private let loginSwitch = NSSwitch()
    private let accessibilityStatus: PermissionStatusView
    private var isApplyingSettings = false
    /// AppKit sends an NSSwitch action while its tracking animation is still
    /// active. Disabling that same switch synchronously can leave its thumb
    /// uncomposited until another redraw occurs.
    private var isHandlingSwitchAction = false

    init(
        settings: TidyTapSettings = .defaults,
        permissionState: TidyTapFeaturePermissionState = .init(),
        appIcon: NSImage? = nil,
        displayVersion: String? = nil,
        renderingMode: RenderingMode = .native,
        localizationBundle: Bundle = .main,
        delegate: SettingsViewControllerDelegate? = nil
    ) {
        self.settings = settings
        self.permissionState = permissionState
        self.appIcon = appIcon ?? NSImage(named: "TidyTap") ?? NSApplication.shared.applicationIconImage
        self.displayVersion = displayVersion
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "0.1.0"
        self.renderingMode = renderingMode
        self.localizationBundle = localizationBundle
        let copy = SettingsViewCopy(bundle: localizationBundle)
        self.copy = copy
        accessibilityStatus = PermissionStatusView(copy: copy)
        self.delegate = delegate
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root: NSView
        switch renderingMode {
        case .native:
            let effect = NSVisualEffectView()
            effect.material = .underWindowBackground
            effect.blendingMode = .withinWindow
            effect.state = .followsWindowActiveState
            root = effect
        case .offscreenSemanticFallback:
            root = SemanticBackgroundView()
        }
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.verticalScrollElasticity = .allowed
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)

        contentDocumentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = contentDocumentView

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 14
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentDocumentView.addSubview(contentStack)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            contentDocumentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            contentDocumentView.heightAnchor.constraint(greaterThanOrEqualTo: scrollView.contentView.heightAnchor),
            contentStack.leadingAnchor.constraint(equalTo: contentDocumentView.leadingAnchor, constant: 28),
            contentStack.trailingAnchor.constraint(equalTo: contentDocumentView.trailingAnchor, constant: -28),
            contentStack.topAnchor.constraint(equalTo: contentDocumentView.topAnchor, constant: 22),
            contentStack.bottomAnchor.constraint(equalTo: contentDocumentView.bottomAnchor, constant: -18)
        ])

        addHeader()
        contentStack.setCustomSpacing(18, after: contentStack.arrangedSubviews.last!)

        addSection(
            title: copy.keyboardSection,
            identifier: ControlIdentifier.keyboardGroup,
            rows: [
                featureRow(
                    symbol: "keyboard",
                    title: copy.capsLockTitle,
                    caption: copy.capsLockCaption,
                    toggle: capsSwitch,
                    identifier: ControlIdentifier.capsSwitch
                ),
                featureRow(
                    symbol: "arrow.down.doc",
                    title: copy.finderCutPasteTitle,
                    caption: copy.finderCutPasteCaption,
                    toggle: finderCutPasteSwitch,
                    identifier: ControlIdentifier.finderCutPasteSwitch
                ),
                clipboardHistoryGroup()
            ]
        )

        let permissions = permissionBlock()
        addSection(
            title: copy.mouseSection,
            identifier: ControlIdentifier.mouseGroup,
            rows: [
                featureRow(
                    symbol: "computermouse",
                    title: copy.mouseWheelTitle,
                    caption: copy.mouseWheelCaption,
                    toggle: wheelSwitch,
                    identifier: ControlIdentifier.wheelSwitch
                ),
                wheelStepRow(),
                featureRow(
                    symbol: "arrow.left.arrow.right",
                    title: copy.sideButtonTitle,
                    caption: copy.sideButtonCaption,
                    toggle: sideSwitch,
                    identifier: ControlIdentifier.sideSwitch
                ),
                permissions
            ]
        )

        addSection(
            title: copy.generalSection,
            identifier: ControlIdentifier.generalGroup,
            rows: [
                featureRow(
                    symbol: "power",
                    title: copy.launchAtLogin,
                    caption: copy.launchAtLoginCaption,
                    toggle: loginSwitch,
                    identifier: ControlIdentifier.loginSwitch
                )
            ]
        )

        statusMessage.font = .systemFont(ofSize: 12)
        statusMessage.identifier = NSUserInterfaceItemIdentifier("settings.apply.status")
        statusMessage.textColor = .secondaryLabelColor
        statusMessage.maximumNumberOfLines = 2
        statusMessage.isHidden = true
        contentStack.addArrangedSubview(statusMessage)
        statusMessage.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        contentStack.addArrangedSubview(footer())
        contentStack.arrangedSubviews.last?.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true

        configureActions()
        applyClipboardSync(enabled: syncEnabled, state: syncState, pauseNeedsRetry: syncPauseNeedsRetry)
        apply(settings)
        applyPermissionState(permissionState)
    }

    func apply(_ settings: TidyTapSettings) {
        self.settings = settings
        guard isViewLoaded else { return }
        capsSwitch.state = settings.capsLockInputSourceSwitching ? .on : .off
        finderCutPasteSwitch.state = settings.finderCutPasteEnabled ? .on : .off
        clipboardHistorySwitch.state = settings.clipboardHistoryEnabled ? .on : .off
        clipboardShortcutButton.title = settings.clipboardHistoryShortcut.map(shortcutTitle) ?? copy.setShortcut
        clipboardPasteStyle.selectItem(at: settings.pasteFormattedTextByDefault ? 1 : 0)
        updateClipboardOptionsVisibility()
        wheelSwitch.state = settings.reverseMouseWheelVertically ? .on : .off
        wheelStepSwitch.state = settings.fixedMouseWheelStepEnabled ? .on : .off
        updateWheelStepPresentation()
        sideSwitch.state = settings.sideButtonNavigation ? .on : .off
        loginSwitch.state = settings.launchAtLogin ? .on : .off
    }

    /// The user-facing Accessibility row always remains visible. Unknown means
    /// the helper has not returned a correlated permission snapshot; it is
    /// never presented as allowed.
    func applyPermissionState(_ state: TidyTapFeaturePermissionState) {
        permissionState = state
        guard isViewLoaded else { return }
        accessibilityStatus.apply(state.accessibility)
    }

    func showApplyStatus(_ status: TidyTapApplyStatus, permission: TidyTapPermission? = nil) {
        let isPending = status.outcome == .pending
        isApplyingSettings = isPending
        setFeatureControlsEnabled(!isPending)
        updateWheelStepPresentation()

        if let message = TidyTapStrings.capsLockApplyMessage(for: status, bundle: localizationBundle) {
            showStatus(message)
            return
        }

        switch status.errorCode {
        case "clipboardHistory.readDenied":
            showStatus(copy.clipboardReadDenied)
            return
        case "clipboardHistory.continuousAccessRequired":
            showStatus(copy.clipboardContinuousAccessRequired)
            return
        case "clipboardHistory.storageFailed", "clipboardHistory.storageRecoveryRequired":
            showStatus(copy.clipboardStorageFailed)
            return
        case "eventTap.invalidClipboardShortcut":
            showStatus(copy.invalidShortcutCaption)
            return
        default:
            break
        }

        switch status.outcome {
        case .pending:
            showStatus(copy.applyingChanges)
        case .applied:
            showStatus(copy.changesApplied)
        case .partiallyApplied, .failed:
            showStatus(permission == nil ? copy.changesCouldNotBeApplied : copy.reviewPermissions)
        case .recoveryRequired:
            showStatus(copy.changesCouldNotBeApplied)
        }
    }

    func showClipboardClearStatus(success: Bool) {
        showStatus(success ? copy.clipboardHistoryCleared : copy.clipboardHistoryClearFailed)
    }

    /// Compatibility entry point for persistence failures that are not a
    /// permission snapshot. This never changes either displayed permission state.
    func showPermissionMessage(_ message: String?, permission: TidyTapPermission? = nil) {
        showStatus(message)
    }

    private func addHeader() {
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 16

        let iconView = NSImageView()
        iconView.image = appIcon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let iconContent = NSView()
        iconContent.translatesAutoresizingMaskIntoConstraints = false
        iconContent.addSubview(iconView)

        let iconGlass = surface(
            content: iconContent,
            cornerRadius: 16
        )
        NSLayoutConstraint.activate([
            iconGlass.widthAnchor.constraint(equalToConstant: 58),
            iconGlass.heightAnchor.constraint(equalToConstant: 58),
            iconView.leadingAnchor.constraint(equalTo: iconContent.leadingAnchor, constant: 5),
            iconView.trailingAnchor.constraint(equalTo: iconContent.trailingAnchor, constant: -5),
            iconView.topAnchor.constraint(equalTo: iconContent.topAnchor, constant: 5),
            iconView.bottomAnchor.constraint(equalTo: iconContent.bottomAnchor, constant: -5)
        ])

        let labels = NSStackView()
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3
        let title = NSTextField(labelWithString: copy.appName)
        title.font = .systemFont(ofSize: 24, weight: .semibold)
        let subtitle = NSTextField(labelWithString: copy.subtitle)
        subtitle.font = .systemFont(ofSize: 14)
        subtitle.textColor = .secondaryLabelColor
        labels.addArrangedSubview(title)
        labels.addArrangedSubview(subtitle)

        header.addArrangedSubview(iconGlass)
        header.addArrangedSubview(labels)
        contentStack.addArrangedSubview(header)
    }

    private func addSection(title: String, identifier: String, rows: [NSView]) {
        let section = NSStackView()
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 7
        section.identifier = NSUserInterfaceItemIdentifier(identifier + ".section")

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .secondaryLabelColor
        section.addArrangedSubview(label)

        let cardContent = NSStackView()
        cardContent.orientation = .vertical
        cardContent.alignment = .leading
        cardContent.spacing = 0
        cardContent.translatesAutoresizingMaskIntoConstraints = false

        for (index, row) in rows.enumerated() {
            if index > 0 {
                cardContent.addArrangedSubview(separator())
            }
            cardContent.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: cardContent.widthAnchor).isActive = true
        }

        let card = surface(content: cardContent, cornerRadius: 14)
        card.identifier = NSUserInterfaceItemIdentifier(identifier)
        section.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true

        contentStack.addArrangedSubview(section)
        section.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
    }

    private func featureRow(
        symbol: String,
        title: String,
        caption: String = "",
        toggle: NSSwitch,
        identifier: String,
        captionView: NSView? = nil
    ) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let icon = symbolImageView(symbol)
        let labels = rowLabels(title: title, caption: caption, captionView: captionView)
        toggle.identifier = NSUserInterfaceItemIdentifier(identifier)
        toggle.setAccessibilityLabel(title)
        toggle.translatesAutoresizingMaskIntoConstraints = false

        [icon, labels, toggle].forEach(row.addSubview)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 60),
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 18),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            labels.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -16),
            toggle.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -18),
            toggle.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
        return row
    }

    private func clipboardOptionsRow() -> NSView {
        let row = NSView()
        row.identifier = NSUserInterfaceItemIdentifier(ControlIdentifier.clipboardOptions)
        row.translatesAutoresizingMaskIntoConstraints = false
        let shortcutLabel = NSTextField(labelWithString: copy.shortcutTitle)
        let styleLabel = NSTextField(labelWithString: copy.defaultPasteTitle)
        for label in [shortcutLabel, styleLabel] {
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.textColor = .secondaryLabelColor
        }
        clipboardShortcutButton.identifier = NSUserInterfaceItemIdentifier(ControlIdentifier.clipboardShortcutButton)
        clipboardShortcutButton.bezelStyle = .rounded
        clipboardShortcutButton.setAccessibilityLabel(copy.changeShortcut)
        clipboardPasteStyle.identifier = NSUserInterfaceItemIdentifier(ControlIdentifier.clipboardPasteStyle)
        clipboardPasteStyle.addItems(withTitles: [copy.pastePlain, copy.pasteFormatted])
        clipboardPasteStyle.setAccessibilityLabel(copy.defaultPasteTitle)

        let shortcutColumn = NSStackView(views: [shortcutLabel, clipboardShortcutButton])
        let styleColumn = NSStackView(views: [styleLabel, clipboardPasteStyle])
        for column in [shortcutColumn, styleColumn] {
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 4
        }
        let columns = NSStackView(views: [shortcutColumn, styleColumn])
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.distribution = .fillEqually
        columns.spacing = 16
        columns.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(columns)
        clipboardClearHistoryButton.identifier = NSUserInterfaceItemIdentifier(ControlIdentifier.clipboardClearHistory)
        clipboardClearHistoryButton.title = copy.clearClipboardHistory
        clipboardClearHistoryButton.isBordered = false
        clipboardClearHistoryButton.contentTintColor = .systemRed
        clipboardClearHistoryButton.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(clipboardClearHistoryButton)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 104),
            columns.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 56),
            columns.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -18),
            columns.topAnchor.constraint(equalTo: row.topAnchor, constant: 8),
            clipboardShortcutButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 130),
            clipboardPasteStyle.widthAnchor.constraint(greaterThanOrEqualToConstant: 130),
            clipboardClearHistoryButton.leadingAnchor.constraint(equalTo: columns.leadingAnchor),
            clipboardClearHistoryButton.topAnchor.constraint(equalTo: columns.bottomAnchor, constant: 6)
        ])
        return row
    }

    private func clipboardHistoryGroup() -> NSView {
        let group = NSStackView()
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 0
        group.translatesAutoresizingMaskIntoConstraints = false
        let toggle = featureRow(
            symbol: "doc.on.clipboard",
            title: copy.clipboardHistoryTitle,
            caption: copy.clipboardHistoryCaption,
            toggle: clipboardHistorySwitch,
            identifier: ControlIdentifier.clipboardHistorySwitch
        )
        let divider = separator()
        let options = clipboardOptionsRow()
        for view in [toggle, divider, options] {
            group.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
        }
        group.addArrangedSubview(separator())
        let sync = clipboardSyncRow()
        group.addArrangedSubview(sync)
        sync.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
        clipboardOptionsSeparator = divider
        clipboardOptionsRowView = options
        return group
    }

    private func clipboardSyncRow() -> NSView {
        clipboardSyncSwitch.target = self
        clipboardSyncSwitch.action = #selector(changeClipboardSync(_:))
        clipboardSyncStatus.font = .systemFont(ofSize: 12)
        clipboardSyncStatus.maximumNumberOfLines = 2
        clipboardSyncStatus.identifier = .init("settings.clipboardHistory.syncStatus")
        clipboardSyncRetry.title = syncText("Retry")
        clipboardSyncRetry.target = self
        clipboardSyncRetry.action = #selector(retryClipboardSync(_:))
        clipboardSyncRetry.bezelStyle = .rounded
        clipboardSyncRetry.controlSize = .small
        clipboardSyncRetry.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        clipboardSyncRetry.setContentCompressionResistancePriority(.required, for: .horizontal)
        clipboardSyncRetry.identifier = .init("settings.clipboardHistory.syncRetry")

        let caption = NSStackView(views: [clipboardSyncStatus, clipboardSyncRetry])
        caption.alignment = .centerY
        caption.spacing = 8
        return featureRow(symbol: "icloud", title: syncText("iCloud sync"), toggle: clipboardSyncSwitch,
            identifier: ControlIdentifier.clipboardSyncSwitch, captionView: caption)
    }

    private func syncText(_ key: String) -> String { localizationBundle.localizedString(forKey: key, value: key, table: nil) }
    func applyClipboardSync(enabled: Bool, state: ClipboardSyncCoordinator.State, pauseNeedsRetry: Bool = false) {
        syncPauseNeedsRetry = pauseNeedsRetry
        syncEnabled = enabled
        syncState = state
        clipboardSyncSwitch.state = enabled ? .on : .off
        let message: String
        switch state {
        case .off: message = "When resumed, saved history and pinboard changes will merge."
        case .starting: message = "Connecting to iCloud…"
        case .syncing: message = "History and pinboard changes sync automatically."
        case .pausing: message = pauseNeedsRetry ? "Could not finish pausing. Retry to confirm sync has stopped." : "Pausing iCloud sync…"
        case .waitingAccount: message = "Sign in to iCloud to resume sync."
        case .configurationError: message = "iCloud sync is unavailable in this version."
        case .failed: message = "iCloud sync could not complete. Your local library is available."
        }
        clipboardSyncStatus.stringValue = syncText(message)
        let needsAttention = pauseNeedsRetry || [.waitingAccount, .configurationError, .failed].contains(state)
        clipboardSyncStatus.textColor = needsAttention ? .systemOrange : .secondaryLabelColor
        clipboardSyncRetry.isHidden = !(pauseNeedsRetry || (enabled && [.waitingAccount, .failed].contains(state)))
    }
    func restoreClipboardSyncAfterSaveFailure(enabled: Bool, state: ClipboardSyncCoordinator.State, pauseNeedsRetry: Bool) {
        applyClipboardSync(enabled: enabled, state: state, pauseNeedsRetry: pauseNeedsRetry)
        clipboardSyncStatus.stringValue = syncText("Could not save the iCloud sync setting.")
        clipboardSyncStatus.textColor = .systemOrange
    }
    @objc private func changeClipboardSync(_ sender: NSSwitch) {
        let desired = sender.state == .on
        if delegate?.settingsViewController(self, didChangeICloudSyncEnabled: desired) == true { return }
        if let onICloudSyncChanged { onICloudSyncChanged(desired) }
        else { sender.state = syncEnabled ? .on : .off }
    }
    @objc private func retryClipboardSync(_ sender: NSButton) { if syncEnabled || syncPauseNeedsRetry { onRetryClipboardSync?() } }

    private func updateClipboardOptionsVisibility() {
        let hidden = clipboardHistorySwitch.state != .on
        clipboardOptionsSeparator?.isHidden = hidden
        clipboardOptionsRowView?.isHidden = hidden
    }

    /// The control remains in the layout while disabled, so switching the
    /// feature on and off never makes the window jump or loses its last value.
    private func wheelStepRow() -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let icon = symbolImageView("line.3.horizontal")
        let labels = rowLabels(title: copy.wheelStepTitle, caption: copy.wheelStepCaption)
        wheelStepSwitch.identifier = NSUserInterfaceItemIdentifier(ControlIdentifier.wheelStepSwitch)
        wheelStepSwitch.setAccessibilityLabel(copy.wheelStepTitle)
        wheelStepSwitch.translatesAutoresizingMaskIntoConstraints = false

        let stepLabel = NSTextField(labelWithString: copy.wheelStepAmountTitle)
        stepLabel.font = .systemFont(ofSize: 12, weight: .medium)
        stepLabel.textColor = .secondaryLabelColor
        stepLabel.setAccessibilityElement(false)
        stepLabel.translatesAutoresizingMaskIntoConstraints = false

        wheelStepSlider.identifier = NSUserInterfaceItemIdentifier(ControlIdentifier.wheelStepSlider)
        wheelStepSlider.minValue = 1
        wheelStepSlider.maxValue = 10
        wheelStepSlider.numberOfTickMarks = 10
        wheelStepSlider.allowsTickMarkValuesOnly = true
        wheelStepSlider.isContinuous = true
        wheelStepSlider.controlSize = .small
        wheelStepSlider.setAccessibilityLabel(copy.wheelStepAmountTitle)
        wheelStepSlider.setAccessibilityHelp(copy.wheelStepAccessibilityHelp)
        wheelStepSlider.translatesAutoresizingMaskIntoConstraints = false

        wheelStepValue.identifier = NSUserInterfaceItemIdentifier(ControlIdentifier.wheelStepValue)
        wheelStepValue.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        wheelStepValue.alignment = .right
        wheelStepValue.setAccessibilityElement(false)
        wheelStepValue.translatesAutoresizingMaskIntoConstraints = false

        [icon, labels, wheelStepSwitch, stepLabel, wheelStepSlider, wheelStepValue].forEach(row.addSubview)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 112),
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 18),
            icon.centerYAnchor.constraint(equalTo: row.topAnchor, constant: 30),
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            labels.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: wheelStepSwitch.leadingAnchor, constant: -16),
            wheelStepSwitch.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -18),
            wheelStepSwitch.centerYAnchor.constraint(equalTo: icon.centerYAnchor),
            stepLabel.leadingAnchor.constraint(equalTo: labels.leadingAnchor),
            stepLabel.centerYAnchor.constraint(equalTo: row.topAnchor, constant: 82),
            wheelStepSlider.leadingAnchor.constraint(equalTo: stepLabel.trailingAnchor, constant: 16),
            wheelStepSlider.centerYAnchor.constraint(equalTo: stepLabel.centerYAnchor),
            wheelStepSlider.trailingAnchor.constraint(equalTo: wheelStepValue.leadingAnchor, constant: -12),
            wheelStepValue.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -18),
            wheelStepValue.centerYAnchor.constraint(equalTo: stepLabel.centerYAnchor),
            wheelStepValue.widthAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        return row
    }

    private func surface(
        content: NSView,
        cornerRadius: CGFloat
    ) -> NSView {
        switch renderingMode {
        case .native:
            if #available(macOS 26.0, *) {
                return GlassCardView(content: content, cornerRadius: cornerRadius)
            }
            return SemanticSurfaceView(content: content, cornerRadius: cornerRadius)
        case .offscreenSemanticFallback:
            return SemanticSurfaceView(content: content, cornerRadius: cornerRadius)
        }
    }

    private func permissionBlock() -> NSView {
        let block = NSView()
        block.identifier = NSUserInterfaceItemIdentifier(ControlIdentifier.mousePermissions)
        block.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(labelWithString: copy.mousePermissionsTitle)
        heading.font = .systemFont(ofSize: 11, weight: .medium)
        heading.textColor = .tertiaryLabelColor
        heading.translatesAutoresizingMaskIntoConstraints = false

        block.addSubview(heading)
        block.addSubview(stack)
        stack.addArrangedSubview(accessibilityStatus)

        NSLayoutConstraint.activate([
            block.heightAnchor.constraint(equalToConstant: 76),
            heading.leadingAnchor.constraint(equalTo: block.leadingAnchor, constant: 18),
            heading.topAnchor.constraint(equalTo: block.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: block.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: block.trailingAnchor),
            stack.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: block.bottomAnchor),
            accessibilityStatus.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return block
    }

    private func configureActions() {
        [capsSwitch, finderCutPasteSwitch, clipboardHistorySwitch, wheelSwitch, wheelStepSwitch, sideSwitch, loginSwitch].forEach {
            $0.target = self
            $0.action = #selector(settingChanged(_:))
        }
        clipboardShortcutButton.target = self
        clipboardShortcutButton.action = #selector(changeClipboardShortcut(_:))
        clipboardPasteStyle.target = self
        clipboardPasteStyle.action = #selector(changePasteStyle(_:))
        clipboardClearHistoryButton.target = self
        clipboardClearHistoryButton.action = #selector(clearClipboardHistory(_:))
        wheelStepSlider.target = self
        wheelStepSlider.action = #selector(wheelStepChanged(_:))
        wheelStepSlider.onDragCompleted = { [weak self] in
            self?.sendSettingsChange()
        }
        accessibilityStatus.button.target = self
        accessibilityStatus.button.action = #selector(requestPermission(_:))
    }

    private func footer() -> NSView {
        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        let version = NSTextField(labelWithString: versionText())
        version.font = .systemFont(ofSize: 12)
        version.textColor = .secondaryLabelColor
        footer.addArrangedSubview(version)
        let checkUpdates = NSButton(title: copy.checkForUpdates, target: self, action: #selector(checkForUpdates(_:)))
        checkUpdates.identifier = NSUserInterfaceItemIdentifier("settings.checkForUpdates")
        checkUpdates.isBordered = false
        checkUpdates.font = .systemFont(ofSize: 12)
        checkUpdates.isEnabled = onCheckForUpdates != nil
        footer.addArrangedSubview(checkUpdates)
        footer.addArrangedSubview(NSView())
        footer.addArrangedSubview(linkButton(title: TidyTapStrings.email, url: TidyTapStrings.emailURL))
        let dot = NSTextField(labelWithString: "·")
        dot.textColor = .tertiaryLabelColor
        footer.addArrangedSubview(dot)
        footer.addArrangedSubview(linkButton(title: copy.githubShort, url: TidyTapStrings.githubURL))
        return footer
    }

    private func rowLabels(title: String, caption: String, captionView: NSView? = nil) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 2
        stack.addArrangedSubview(titleLabel)
        if let captionView {
            stack.addArrangedSubview(captionView)
            return stack
        }
        let captionLabel = NSTextField(labelWithString: caption)
        captionLabel.font = .systemFont(ofSize: 12)
        captionLabel.textColor = .secondaryLabelColor
        captionLabel.lineBreakMode = .byWordWrapping
        captionLabel.maximumNumberOfLines = 2
        stack.addArrangedSubview(captionLabel)
        return stack
    }

    private func symbolImageView(_ symbol: String) -> NSImageView {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        view.contentTintColor = .secondaryLabelColor
        view.symbolConfiguration = .init(pointSize: 18, weight: .regular)
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }

    private func separator() -> NSBox {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return separator
    }

    private func showStatus(_ message: String?) {
        statusMessage.stringValue = message ?? ""
        statusMessage.isHidden = message?.isEmpty != false
    }

    private func updateWheelStepPresentation() {
        let value = min(max(settings.mouseWheelStepLines, 1), 10)
        if wheelStepSlider.integerValue != value {
            wheelStepSlider.integerValue = value
        }
        wheelStepValue.stringValue = copy.wheelStepValue(value)
        wheelStepSlider.setAccessibilityValue(copy.wheelStepValue(value))
        wheelStepSlider.isEnabled = settings.fixedMouseWheelStepEnabled && !isApplyingSettings
    }

    private func setFeatureControlsEnabled(_ isEnabled: Bool) {
        let update = { [weak self] in
            guard let self else { return }
            [capsSwitch, finderCutPasteSwitch, clipboardHistorySwitch, wheelSwitch, wheelStepSwitch, sideSwitch, loginSwitch].forEach {
                $0.isEnabled = isEnabled
            }
            clipboardShortcutButton.isEnabled = isEnabled
            clipboardPasteStyle.isEnabled = isEnabled
            clipboardClearHistoryButton.isEnabled = isEnabled
        }

        // A pending status can be delivered synchronously from the action
        // callback. Finish the native tracking turn before disabling controls;
        // this is event-loop ordering, not a timed redraw workaround.
        if isHandlingSwitchAction && !isEnabled {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isApplyingSettings else { return }
                update()
            }
        } else {
            update()
        }
    }

    private func sendSettingsChange() {
        if delegate?.settingsViewController(self, didChange: settings) != true {
            onSettingsChange?(settings)
        }
    }

    private func versionText() -> String {
        String(format: copy.versionFormat, displayVersion)
    }

    @objc private func checkForUpdates(_ sender: NSButton) {
        onCheckForUpdates?()
    }

    private func linkButton(title: String, url: URL) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(openLink(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(url.absoluteString)
        button.isBordered = false
        button.font = .systemFont(ofSize: 12)
        button.contentTintColor = .secondaryLabelColor
        return button
    }

    @objc private func settingChanged(_ sender: NSSwitch) {
        switch sender {
        case capsSwitch:
            settings.capsLockInputSourceSwitching = sender.state == .on
        case finderCutPasteSwitch:
            settings.finderCutPasteEnabled = sender.state == .on
        case clipboardHistorySwitch:
            let isFirstActivation = sender.state == .on && !settings.clipboardHistoryEnabled
            if sender.state == .on, settings.clipboardHistoryShortcut == nil {
                guard let shortcut = recordClipboardShortcut() else {
                    sender.state = .off
                    return
                }
                settings.clipboardHistoryShortcut = shortcut
                clipboardShortcutButton.title = shortcutTitle(shortcut)
            }
            settings.clipboardHistoryEnabled = sender.state == .on
            // The helper has not confirmed registration yet. Keep the switch
            // and its options off until apply(_:) receives the effective state.
            if isFirstActivation { sender.state = .off }
            updateClipboardOptionsVisibility()
        case wheelSwitch:
            settings.reverseMouseWheelVertically = sender.state == .on
        case wheelStepSwitch:
            settings.fixedMouseWheelStepEnabled = sender.state == .on
            updateWheelStepPresentation()
        case sideSwitch:
            settings.sideButtonNavigation = sender.state == .on
        case loginSwitch:
            settings.launchAtLogin = sender.state == .on
        default:
            return
        }

        isHandlingSwitchAction = true
        sendSettingsChange()
        isHandlingSwitchAction = false
    }

    @objc private func changeClipboardShortcut(_ sender: NSButton) {
        guard let shortcut = recordClipboardShortcut() else { return }
        settings.clipboardHistoryShortcut = shortcut
        sendSettingsChange()
    }

    @objc private func changePasteStyle(_ sender: NSPopUpButton) {
        settings.pasteFormattedTextByDefault = sender.indexOfSelectedItem == 1
        sendSettingsChange()
    }

    @objc private func clearClipboardHistory(_ sender: NSButton) {
        let alert = NSAlert()
        alert.messageText = copy.clearClipboardHistoryQuestion
        alert.informativeText = copy.clearClipboardHistoryExplanation
        alert.addButton(withTitle: copy.clearClipboardHistory)
        alert.addButton(withTitle: copy.cancel)
        if alert.runModal() == .alertFirstButtonReturn {
            onClearClipboardHistory?()
        }
    }

    private func recordClipboardShortcut() -> TidyTapClipboardShortcut? {
        if let captureClipboardShortcut { return captureClipboardShortcut() }
        let alert = NSAlert()
        alert.messageText = copy.recordShortcutTitle
        alert.informativeText = copy.clipboardStorageNotice
        let recorder = ClipboardShortcutRecorder(
            prompt: copy.recordShortcutCaption,
            inactivePrompt: copy.startShortcutPrompt,
            invalidPrompt: copy.invalidShortcutCaption,
            startTitle: copy.startShortcutRecording,
            retryTitle: copy.retryShortcutRecording
        )
        alert.accessoryView = recorder
        alert.addButton(withTitle: copy.saveShortcut)
        alert.addButton(withTitle: copy.cancel)
        alert.buttons[0].isEnabled = false
        recorder.onShortcut = { [weak alert] shortcut in
            alert?.buttons.first?.isEnabled = shortcut != nil
        }
        alert.window.initialFirstResponder = recorder.startButton
        return alert.runModal() == .alertFirstButtonReturn ? recorder.shortcut : nil
    }

    private func shortcutTitle(_ shortcut: TidyTapClipboardShortcut) -> String {
        let flags = CGEventFlags(rawValue: shortcut.modifiers)
        var title = ""
        if flags.contains(.maskControl) { title += "⌃" }
        if flags.contains(.maskAlternate) { title += "⌥" }
        if flags.contains(.maskShift) { title += "⇧" }
        if flags.contains(.maskCommand) { title += "⌘" }
        return title + shortcut.displayName
    }

    @objc private func wheelStepChanged(_ sender: NSSlider) {
        guard sender.isEnabled else { return }
        settings.mouseWheelStepLines = min(max(sender.integerValue, 1), 10)
        updateWheelStepPresentation()

        // Sliders emit continuously while the mouse is dragged. Keep the
        // number truthful in that interval, but persist/apply only once the
        // gesture ends. Keyboard arrows and accessibility adjustments arrive
        // as discrete actions and are committed one at a time.
        if (sender as? WheelStepSlider)?.isDraggingMouse == true {
            return
        }
        sendSettingsChange()
    }

    @objc private func requestPermission(_ sender: NSButton) {
        guard let rawValue = sender.identifier?.rawValue,
              let permission = TidyTapPermission(rawValue: rawValue) else {
            return
        }
        if delegate?.settingsViewControllerRequestsPermissionSettings(self, permission: permission) != true {
            onPermissionSettingsRequest?(permission)
        }
    }

    @objc private func openLink(_ sender: NSButton) {
        guard let value = sender.identifier?.rawValue,
              let url = URL(string: value) else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

@MainActor
final class ClipboardShortcutRecorder: NSView {
    let startButton: NSButton
    private let label: NSTextField
    private let prompt: String
    private let inactivePrompt: String
    private let invalidPrompt: String
    private let startTitle: String
    private let retryTitle: String
    private(set) var isCapturing = false
    private(set) var shortcut: TidyTapClipboardShortcut?
    var onShortcut: ((TidyTapClipboardShortcut?) -> Void)?
    var statusText: String { label.stringValue }

    init(prompt: String, inactivePrompt: String, invalidPrompt: String,
         startTitle: String, retryTitle: String) {
        self.prompt = prompt
        self.inactivePrompt = inactivePrompt
        self.invalidPrompt = invalidPrompt
        self.startTitle = startTitle
        self.retryTitle = retryTitle
        label = NSTextField(labelWithString: inactivePrompt)
        startButton = NSButton(title: startTitle, target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 380, height: 88))
        label.frame = NSRect(x: 4, y: 48, width: 372, height: 28)
        label.alignment = .center
        label.font = .systemFont(ofSize: 15, weight: .medium)
        addSubview(label)
        startButton.frame = NSRect(x: 120, y: 8, width: 140, height: 32)
        startButton.bezelStyle = .rounded
        startButton.target = self
        startButton.action = #selector(beginCapture(_:))
        addSubview(startButton)
        setAccessibilityLabel(inactivePrompt)
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    @objc private func beginCapture(_ sender: NSButton) {
        shortcut = nil
        onShortcut?(nil)
        isCapturing = window?.makeFirstResponder(self) == true
        label.stringValue = isCapturing ? prompt : inactivePrompt
        startButton.title = startTitle
    }

    @objc private func windowDidResignKey(_ notification: Notification) {
        guard isCapturing else { return }
        isCapturing = false
        label.stringValue = inactivePrompt
        startButton.title = startTitle
    }

    override func flagsChanged(with event: NSEvent) {
        guard isCapturing else { return }
        let symbols = modifierSymbols(event.modifierFlags)
        label.stringValue = symbols.isEmpty ? prompt : symbols + "…"
    }

    override func keyDown(with event: NSEvent) {
        guard isCapturing else { return }
        if event.keyCode == 53 {
            super.keyDown(with: event)
            return
        }
        let flags = event.modifierFlags
        var modifiers: UInt64 = 0
        if flags.contains(.control) { modifiers |= CGEventFlags.maskControl.rawValue }
        if flags.contains(.option) { modifiers |= CGEventFlags.maskAlternate.rawValue }
        if flags.contains(.shift) { modifiers |= CGEventFlags.maskShift.rawValue }
        if flags.contains(.command) { modifiers |= CGEventFlags.maskCommand.rawValue }
        let displayKey = event.charactersIgnoringModifiers?.uppercased()
        var candidate = TidyTapClipboardShortcut(
            keyCode: Int64(event.keyCode),
            modifiers: modifiers,
            displayKey: displayKey?.isEmpty == false ? displayKey : nil
        )
        candidate.displayKey = candidate.displayName
        shortcut = candidate.isValid ? candidate : nil
        if let shortcut {
            label.stringValue = modifierSymbols(flags) + shortcut.displayName
            startButton.title = retryTitle
            isCapturing = false
        } else {
            label.stringValue = invalidPrompt
        }
        onShortcut?(shortcut)
    }

    private func modifierSymbols(_ flags: NSEvent.ModifierFlags) -> String {
        var symbols = ""
        if flags.contains(.control) { symbols += "⌃" }
        if flags.contains(.option) { symbols += "⌥" }
        if flags.contains(.shift) { symbols += "⇧" }
        if flags.contains(.command) { symbols += "⌘" }
        return symbols
    }
}

private struct SettingsViewCopy {
    let appName: String
    let subtitle: String
    let keyboardSection: String
    let mouseSection: String
    let generalSection: String
    let capsLockTitle: String
    let capsLockCaption: String
    let finderCutPasteTitle: String
    let finderCutPasteCaption: String
    let clipboardHistoryTitle: String
    let clipboardHistoryCaption: String
    let shortcutTitle: String
    let setShortcut: String
    let changeShortcut: String
    let recordShortcutTitle: String
    let recordShortcutCaption: String
    let startShortcutPrompt: String
    let startShortcutRecording: String
    let retryShortcutRecording: String
    let clipboardStorageNotice: String
    let invalidShortcutCaption: String
    let clipboardReadDenied: String
    let clipboardContinuousAccessRequired: String
    let clipboardStorageFailed: String
    let clearClipboardHistory: String
    let clearClipboardHistoryQuestion: String
    let clearClipboardHistoryExplanation: String
    let clipboardHistoryCleared: String
    let clipboardHistoryClearFailed: String
    let saveShortcut: String
    let cancel: String
    let defaultPasteTitle: String
    let pastePlain: String
    let pasteFormatted: String
    let mouseWheelTitle: String
    let mouseWheelCaption: String
    let wheelStepTitle: String
    let wheelStepCaption: String
    let wheelStepAmountTitle: String
    let wheelStepAccessibilityHelp: String
    let sideButtonTitle: String
    let sideButtonCaption: String
    let launchAtLogin: String
    let launchAtLoginCaption: String
    let versionFormat: String
    let checkForUpdates: String
    let mousePermissionsTitle: String
    let accessibilityPermissionTitle: String
    let accessibilityPermissionCaption: String
    let permissionAllowed: String
    let permissionMissing: String
    let permissionNotChecked: String
    let permissionSettingsAction: String
    let openAccessibilitySettings: String
    let applyingChanges: String
    let changesApplied: String
    let changesCouldNotBeApplied: String
    let reviewPermissions: String
    let githubShort: String

    func wheelStepValue(_ lines: Int) -> String {
        lines == 1 ? wheelStepSingularValue : String(format: wheelStepValueFormat, lines)
    }

    private let wheelStepValueFormat: String
    private let wheelStepSingularValue: String

    init(bundle: Bundle) {
        func text(_ key: String) -> String {
            bundle.localizedString(forKey: key, value: key, table: nil)
        }

        appName = text("TidyTap")
        subtitle = text("Keyboard and mouse, simply")
        keyboardSection = text("Keyboard")
        mouseSection = text("Mouse")
        generalSection = text("General")
        capsLockTitle = text("Caps Lock input switching")
        capsLockCaption = text("Switch input sources without changing letter case")
        finderCutPasteTitle = text("Use cut in Finder")
        finderCutPasteCaption = text("Cut with ⌘X and move with ⌘V")
        clipboardHistoryTitle = text("Clipboard history")
        clipboardHistoryCaption = text("Search and paste copied text and images")
        shortcutTitle = text("Shortcut · Suggested ⌥V")
        setShortcut = text("Set shortcut")
        changeShortcut = text("Change shortcut")
        recordShortcutTitle = text("Record shortcut")
        recordShortcutCaption = text("Press the keys you want to use.")
        startShortcutPrompt = text("Suggested: ⌥V. Click Start Recording to choose a shortcut.")
        startShortcutRecording = text("Start Recording")
        retryShortcutRecording = text("Record Again")
        clipboardStorageNotice = text("TidyTap may read the current clipboard once to check access, without saving it. New copies are saved on this Mac for up to 7 days (1,000 items, 50 MiB total, 10 MiB each). Pasting an item from history renews its 7-day period. Turning history off stops collecting new copies; saved items remain until they expire.")
        invalidShortcutCaption = text("Use Command, Option, or Control with a key.")
        clipboardReadDenied = text("Clipboard access is denied. Allow TidyTap to read the clipboard, then turn history on again.")
        clipboardContinuousAccessRequired = text("In System Settings, always allow TidyTap to read the clipboard, then turn history on again.")
        clipboardStorageFailed = text("Clipboard history could not save copied content and was turned off.")
        clearClipboardHistory = text("Clear all history")
        clearClipboardHistoryQuestion = text("Delete all clipboard history?")
        clearClipboardHistoryExplanation = text("This removes saved history. The current clipboard stays unchanged.")
        clipboardHistoryCleared = text("Clipboard history was deleted.")
        clipboardHistoryClearFailed = text("Clipboard history could not be deleted.")
        saveShortcut = text("Save")
        cancel = text("Cancel")
        defaultPasteTitle = text("Default paste")
        pastePlain = text("Without formatting")
        pasteFormatted = text("With formatting")
        mouseWheelTitle = text("Reverse wheel direction")
        mouseWheelCaption = text("Keep trackpad scrolling unchanged")
        wheelStepTitle = text("Fixed wheel step size")
        wheelStepCaption = text("Scroll a consistent amount for each wheel click")
        wheelStepAmountTitle = text("Step size")
        wheelStepAccessibilityHelp = text("Use the arrow keys to choose one to ten lines per wheel step")
        wheelStepValueFormat = text("%d lines")
        wheelStepSingularValue = text("1 line")
        sideButtonTitle = text("Side-button navigation")
        sideButtonCaption = text("Back and forward in Safari and Finder")
        launchAtLogin = text("Start at login")
        launchAtLoginCaption = text("Keep TidyTap ready after you sign in")
        versionFormat = text("Version %@")
        checkForUpdates = text("Check for Updates…")
        mousePermissionsTitle = text("PERMISSIONS FOR INPUT FEATURES")
        accessibilityPermissionTitle = text("Accessibility")
        accessibilityPermissionCaption = text("Required for mouse, Finder cut/paste, and clipboard history")
        permissionAllowed = text("Allowed")
        permissionMissing = text("Missing")
        permissionNotChecked = text("Not checked")
        permissionSettingsAction = text("Settings")
        openAccessibilitySettings = text("Open Accessibility Settings")
        applyingChanges = text("Applying changes…")
        changesApplied = text("Changes applied.")
        changesCouldNotBeApplied = text("Changes could not be applied.")
        reviewPermissions = text("Review the input feature permission status below.")
        githubShort = "GitHub"
    }
}

@MainActor
private final class PermissionStatusView: NSView {
    let button: NSButton
    private let copy: SettingsViewCopy
    private let statusIcon = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")

    init(copy: SettingsViewCopy) {
        self.copy = copy
        button = NSButton(title: copy.permissionSettingsAction, target: nil, action: nil)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        identifier = NSUserInterfaceItemIdentifier(SettingsViewController.ControlIdentifier.accessibilityPermission)

        let labels = NSStackView()
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 1
        labels.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: copy.accessibilityPermissionTitle)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        let caption = NSTextField(labelWithString: copy.accessibilityPermissionCaption)
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = .secondaryLabelColor
        labels.addArrangedSubview(title)
        labels.addArrangedSubview(caption)

        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        statusIcon.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        statusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let status = NSStackView(views: [statusIcon, statusLabel])
        status.orientation = .horizontal
        status.alignment = .centerY
        status.spacing = 4
        status.translatesAutoresizingMaskIntoConstraints = false

        button.identifier = NSUserInterfaceItemIdentifier(TidyTapPermission.accessibility.rawValue)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
        button.setAccessibilityLabel(copy.openAccessibilitySettings)
        button.translatesAutoresizingMaskIntoConstraints = false

        [statusIcon, labels, status, button].forEach(addSubview)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 46),
            statusIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            statusIcon.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusIcon.widthAnchor.constraint(equalToConstant: 18),
            statusIcon.heightAnchor.constraint(equalToConstant: 18),
            labels.leadingAnchor.constraint(equalTo: statusIcon.trailingAnchor, constant: 10),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: labels.trailingAnchor, constant: 12),
            status.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.leadingAnchor.constraint(equalTo: status.trailingAnchor, constant: 10),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            button.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(_ state: TidyTapPermissionState) {
        switch state {
        case .unknown:
            statusIcon.image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil)
            statusIcon.contentTintColor = .secondaryLabelColor
            statusLabel.stringValue = copy.permissionNotChecked
            statusLabel.textColor = .secondaryLabelColor
        case .authorized:
            statusIcon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
            statusIcon.contentTintColor = .systemGreen
            statusLabel.stringValue = copy.permissionAllowed
            statusLabel.textColor = .systemGreen
        case .denied:
            statusIcon.image = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: nil)
            statusIcon.contentTintColor = .systemOrange
            statusLabel.stringValue = copy.permissionMissing
            statusLabel.textColor = .systemOrange
        }
        setAccessibilityValue(statusLabel.stringValue)
    }
}

/// NSSlider sends its action repeatedly while a continuous mouse drag is in
/// progress. This separates the live visual update from the one persistence
/// request emitted after the mouse button is released.
@MainActor
private final class WheelStepSlider: NSSlider {
    var onDragCompleted: (() -> Void)?
    private(set) var isDraggingMouse = false

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isDraggingMouse = true
        super.mouseDown(with: event)
        isDraggingMouse = false
        onDragCompleted?()
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return }
        let delta: Int
        switch event.keyCode {
        case 123, 125: delta = -1
        case 124, 126: delta = 1
        default:
            super.keyDown(with: event)
            return
        }
        let next = min(max(integerValue + delta, Int(minValue)), Int(maxValue))
        guard next != integerValue else { return }
        integerValue = next
        _ = sendAction(action, to: target)
    }
}

@MainActor
private final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// A compact, system-rendered glass surface. All card content is assigned via
/// `contentView`; arbitrary subviews are deliberately not layered over the glass.
@MainActor
@available(macOS 26.0, *)
private final class GlassCardView: NSGlassEffectView {
    init(content: NSView, cornerRadius: CGFloat) {
        super.init(frame: .zero)
        style = .regular
        self.cornerRadius = cornerRadius
        translatesAutoresizingMaskIntoConstraints = false
        contentView = content
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class SemanticBackgroundView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateLayer() {
        super.updateLayer()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
    }
}

@MainActor
private final class SemanticSurfaceView: NSView {
    init(content: NSView, cornerRadius: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = 0.5
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateLayer() {
        super.updateLayer()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
        }
    }
}

@MainActor
protocol SettingsViewControllerDelegate: AnyObject {
    func settingsViewController(_ controller: SettingsViewController, didChangeICloudSyncEnabled enabled: Bool) -> Bool
    /// Return true when the delegate handled the action; false selects the
    /// controller's closure fallback.
    func settingsViewController(_ controller: SettingsViewController, didChange settings: TidyTapSettings) -> Bool
    func settingsViewControllerRequestsPermissionSettings(_ controller: SettingsViewController, permission: TidyTapPermission) -> Bool
}

extension SettingsViewControllerDelegate {
    func settingsViewController(_ controller: SettingsViewController, didChangeICloudSyncEnabled enabled: Bool) -> Bool { false }
}
