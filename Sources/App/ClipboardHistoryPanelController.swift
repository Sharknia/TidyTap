import AppKit
import ImageIO
import OSLog
import TidyTapInputEngine

enum ClipboardHistoryDiagnostics {
    static let log = Logger(subsystem: TidyTapProduct.appBundleIdentifier, category: "clipboard-performance")

    static func milliseconds(from start: TimeInterval, to end: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        Int((max(0, end - start) * 1_000).rounded())
    }
}

private final class ClipboardHistoryImagePreview: NSImageView {
    override func draw(_ dirtyRect: NSRect) {
        let started = ProcessInfo.processInfo.systemUptime
        super.draw(dirtyRect)
        let duration = ClipboardHistoryDiagnostics.milliseconds(from: started)
        if duration >= 16 {
            ClipboardHistoryDiagnostics.log.notice("image_preview_draw ms=\(duration, privacy: .public)")
        }
    }
}

private final class ClipboardHistoryRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.24).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 2), xRadius: 8, yRadius: 8).fill()
    }
}

private final class ClipboardHistoryCellView: NSTableCellView {
    var entryID: UUID?
}

private final class ClipboardHistoryTableView: NSTableView {
    var allowsInteraction = true
    override var acceptsFirstResponder: Bool { allowsInteraction && super.acceptsFirstResponder }

    override func mouseDown(with event: NSEvent) {
        if allowsInteraction { super.mouseDown(with: event) }
    }
}

private final class PinboardTextEditor: NSTextView {
    private let editUndoManager = UndoManager()
    override var undoManager: UndoManager? { editUndoManager }

    override func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard selectedRange().length > 0 else { return false }
        let selection = (string as NSString).substring(with: selectedRange())
        return ClipboardPasteboardWriter.write(.text(plain: selection, rtf: nil, html: nil), style: .plain, to: pasteboard)
    }
}

struct ClipboardPasteKeyState {
    private var pendingReverseStyle: Bool?

    mutating func handle(
        type: NSEvent.EventType,
        keyCode: UInt16,
        isRepeat: Bool,
        shiftHeld: Bool
    ) -> (consumed: Bool, reverseStyle: Bool?) {
        guard keyCode == 36 || keyCode == 76 else { return (false, nil) }
        switch type {
        case .keyDown:
            if !isRepeat && pendingReverseStyle == nil {
                pendingReverseStyle = shiftHeld
            }
            return (true, nil)
        case .keyUp:
            guard let pendingReverseStyle else { return (false, nil) }
            self.pendingReverseStyle = nil
            return (true, pendingReverseStyle)
        default:
            return (false, nil)
        }
    }

    mutating func reset() { pendingReverseStyle = nil }
}

struct ClipboardPaneKeyState {
    private var held = Set<UInt16>()
    mutating func handle(_ event: NSEvent) -> (consumed: Bool, pane: ClipboardHistoryPanelController.Pane?) {
        if event.type == .keyUp { return (held.remove(event.keyCode) != nil, nil) }
        guard event.type == .keyDown else { return (false, nil) }
        if held.contains(event.keyCode) { return (true, nil) }
        guard !event.isARepeat,
              event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
              let character = event.charactersIgnoringModifiers, character == "1" || character == "2" else { return (false, nil) }
        held.insert(event.keyCode)
        return (true, character == "1" ? .history : .pinned)
    }
    mutating func reject(_ keyCode: UInt16) { held.remove(keyCode) }
    mutating func reset() { held.removeAll() }
}

@MainActor
final class ClipboardHistoryPanelController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate, NSTextViewDelegate {
    private static let textRowCharacterLimit = 200
    private static let textPreviewCharacterLimit = 20_000
    private static let backgroundSearchThreshold = 1_000_000

    private struct SearchCandidate: Sendable {
        let id: UUID
        let text: String
    }

    private enum SelectionTarget: Sendable {
        case none
        case first
        case id(UUID)
        case row(Int)
        case preserving(UUID?, Int)
    }

    typealias LibrarySnapshot = ClipboardLibrarySnapshot
    enum Pane: Int { case history, pinned }
    private struct PaneState { var query: String; var filter: Int; var selection: UUID?; var scroll: NSPoint }
    private struct PinDraft {
        let route: ClipboardLibraryRouter.Route
        let source: ClipboardLibraryStore.PinEditSource
        var text: String
        var sourceMissing = false
        var committedID: UUID?
    }
    private(set) var pane: Pane = .history
    private var paneSwitchSequence = 0
    private var paneStates = [Pane: PaneState]()
    private(set) var libraryRevision = 0
    private var library = LibrarySnapshot(entries: [], historyOrder: [], pinnedOrder: []) {
        didSet { libraryRevision &+= 1 }
    }
    private let localizationBundle: Bundle
    private let onOpenSettings: (() -> Void)?
    private let scopeControl = NSSegmentedControl()
    private let pinButton = NSButton()
    private let editButton = NSButton()
    private let cancelEditButton = NSButton()
    private let saveEditButton = NSButton()
    private let pinEditor = PinboardTextEditor()
    private var footerTrailing: NSLayoutConstraint?
    private var editStore: ClipboardLibraryHandle?
    private var pinDraft: PinDraft?
    private var editingPin = false
    private var pinEditingAvailable = true
    private var displaySession = UUID()
    private var pendingMutation: UUID?
    private var mutationError: String?
    private var pasteError: String?
    private var pendingScroll: NSPoint?
    private var paneKeyState = ClipboardPaneKeyState()
    private var onSetPinned: ((UUID, Bool, @escaping (Result<LibrarySnapshot, Error>) -> Void) -> Void)?
    private var onDeleteHistory: ((UUID, @escaping (Result<LibrarySnapshot, Error>) -> Void) -> Void)?
    let panel: NSPanel
    private(set) var pasteScreen: NSScreen?
    private let searchField = NSSearchField()
    private let contentFilter = NSSegmentedControl()
    private let listScroll = NSScrollView()
    private let tableView = ClipboardHistoryTableView()
    private let thumbnailPlaceholder = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
    private let thumbnails: NSCache<NSUUID, NSImage> = {
        let cache = NSCache<NSUUID, NSImage>()
        cache.countLimit = 256
        return cache
    }()
    private let thumbnailQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private var pendingThumbnails = Set<UUID>()
    private let textPreview = NSTextView()
    private let textScroll = NSScrollView()
    private let imagePreview = ClipboardHistoryImagePreview()
    private let previewImages: NSCache<NSUUID, NSImage> = {
        let cache = NSCache<NSUUID, NSImage>()
        cache.countLimit = 6
        return cache
    }()
    private let previewQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private var previewEntryID: UUID?
    private let emptyStateLabel = NSTextField(labelWithString: "")
    private let previousAttempt = NSTextField(labelWithString: "")
    private var previousAttemptHeight: NSLayoutConstraint!
    private let footer = NSTextField(labelWithString: "")
    private let deleteButton = NSButton()
    private var entries = [ClipboardHistoryEntry]()
    private var filtered = [ClipboardHistoryEntry]()
    private var pasteFormattedByDefault = false
    private var latestCopyTooLarge = false
    private var onPaste: ((ClipboardHistoryEntry, ClipboardTextPasteStyle) -> Void)?
    private var onCancel: ((Bool) -> Void)?
    private var keyMonitor: Any?
    private var pasteKeyState = ClipboardPasteKeyState()
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var isFiltering = false
    private var inFlightSelection: SelectionTarget?

    init(localizationBundle: Bundle = .main, onOpenSettings: (() -> Void)? = nil) {
        self.localizationBundle = localizationBundle
        self.onOpenSettings = onOpenSettings
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 460),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init()
        panel.title = text("Clipboard history")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        buildContent()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, self.panel.isKeyWindow else { return event }
            return self.handleKey(event)
        }
    }

    private func text(_ key: String) -> String { localizationBundle.localizedString(forKey: key, value: key, table: nil) }

    func setPreviousAttempt(_ message: String?) { pasteError = message; updateErrorLabel() }
    private func updateErrorLabel() {
        let accountMessage = !pinEditingAvailable && pane == .pinned
            ? text("Pin editing is paused until the iCloud account is confirmed.") : nil
        let missingSourceMessage = editingPin && pinDraft?.sourceMissing == true
            ? text("The original is no longer pinned.") : nil
        let messages = [pasteError, mutationError ?? missingSourceMessage ?? accountMessage].compactMap { $0 }
        previousAttempt.stringValue = messages.joined(separator: "\n")
        previousAttempt.toolTip = previousAttempt.stringValue
        previousAttempt.isHidden = messages.isEmpty
        previousAttemptHeight.constant = CGFloat(messages.count * 18)
    }

    var isVisible: Bool { panel.isVisible }
    var searchQuery: String { imagesOnly ? "" : searchField.stringValue }
    private var imagesOnly: Bool { contentFilter.selectedSegment == 1 }
    private var effectiveQuery: String { searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var preventsAutomaticSelection: Bool { latestCopyTooLarge && effectiveQuery.isEmpty }
    var selectedEntry: ClipboardHistoryEntry? {
        filtered.indices.contains(tableView.selectedRow) ? filtered[tableView.selectedRow] : nil
    }
    var visibleCount: Int { filtered.count }
    func sourcePosition(for id: UUID) -> (index: Int, count: Int) {
        (entries.firstIndex(where: { $0.id == id }) ?? -1, entries.count)
    }

    private func valid(_ snapshot: LibrarySnapshot) -> Bool {
        let ids = Set(snapshot.entries.map(\.id))
        return ids.count == snapshot.entries.count && Set(snapshot.historyOrder).count == snapshot.historyOrder.count
            && Set(snapshot.pinnedOrder).count == snapshot.pinnedOrder.count
            && ids == Set(snapshot.historyOrder).union(snapshot.pinnedOrder)
    }
    private func loadPaneEntries() {
        let order = pane == .history ? library.historyOrder : library.pinnedOrder
        let map = Dictionary(uniqueKeysWithValues: library.entries.map { ($0.id, $0) })
        entries = order.compactMap { map[$0] }
    }
    func updateEntries(_ snapshot: LibrarySnapshot, latestCopyTooLarge: Bool = false) {
        guard valid(snapshot) else { mutationError = text("Could not update clipboard library."); updateErrorLabel(); return }
        library = snapshot; self.latestCopyTooLarge = latestCopyTooLarge; loadPaneEntries()
        if !panel.isVisible {
            let containsImage = entries.contains { if case .image = $0.content { return true }; return false }
            panel.setContentSize(NSSize(width: 800, height: min(504, max(containsImage ? 424 : 304, 204 + CGFloat(min(entries.count, 7)) * 42))))
        }
        applyFilter(selection: defaultSearchSelection())
    }
    func refreshPreservingSelection(_ snapshot: LibrarySnapshot, latestCopyTooLarge: Bool = false) {
        guard valid(snapshot) else { mutationError = text("Could not update clipboard library."); updateErrorLabel(); return }
        let selection = isFiltering ? (inFlightSelection ?? .preserving(selectedEntry?.id, tableView.selectedRow))
            : .preserving(selectedEntry?.id, tableView.selectedRow)
        if pendingScroll == nil { pendingScroll = listScroll.contentView.bounds.origin }
        library = snapshot; self.latestCopyTooLarge = latestCopyTooLarge; loadPaneEntries()
        refreshDraftSource()
        applyFilter(selection: selection)
    }

    @discardableResult
    func switchPane(_ next: Pane) -> Bool {
        guard next != pane || editingPin else { return true }
        let isVisible = panel.isVisible
        let started = ProcessInfo.processInfo.systemUptime
        let requestedPane = next.rawValue
        paneSwitchSequence &+= 1
        let switchID = paneSwitchSequence
        let log = ClipboardHistoryDiagnostics.log
        if isVisible {
            let inputAge = NSApp.currentEvent.map { ClipboardHistoryDiagnostics.milliseconds(from: $0.timestamp, to: started) } ?? -1
            log.notice("pane_switch_start id=\(switchID, privacy: .public) target=\(requestedPane, privacy: .public) input_age_ms=\(inputAge, privacy: .public)")
        }
        guard !editingPin else {
            scopeControl.selectedSegment = pane.rawValue
            if isVisible { log.notice("pane_switch_blocked id=\(switchID, privacy: .public) reason=editing") }
            return false
        }
        let responder = panel.firstResponder
        let editor = responder as? NSTextView
        if isVisible && (!panel.makeFirstResponder(nil) || editor?.hasMarkedText() == true) {
            scopeControl.selectedSegment = pane.rawValue
            if let responder { panel.makeFirstResponder(responder) }
            let duration = ClipboardHistoryDiagnostics.milliseconds(from: started)
            log.notice("pane_switch_blocked id=\(switchID, privacy: .public) reason=focus_or_ime ms=\(duration, privacy: .public)")
            return false
        }
        let focusReleased = ProcessInfo.processInfo.systemUptime
        let currentID: UUID?
        if isFiltering, let inFlightSelection {
            switch inFlightSelection {
            case .preserving(let id, _): currentID = id
            case .id(let id): currentID = id
            default: currentID = nil
            }
        } else { currentID = selectedEntry?.id }
        paneStates[pane] = PaneState(query: searchField.stringValue, filter: contentFilter.selectedSegment,
                                    selection: currentID, scroll: pendingScroll ?? listScroll.contentView.bounds.origin)
        searchGeneration &+= 1; searchTask?.cancel(); searchTask = nil; pasteKeyState.reset()
        pane = next; scopeControl.selectedSegment = next.rawValue
        if !pinEditingAvailable { updateErrorLabel() }
        let state = paneStates[next]
        searchField.stringValue = state?.query ?? ""; contentFilter.selectedSegment = state?.filter ?? 0
        searchField.isEnabled = !imagesOnly; loadPaneEntries()
        pendingScroll = state?.scroll ?? .zero
        let candidate = state?.selection ?? currentID
        applyFilter(selection: candidate.map(SelectionTarget.id) ?? defaultSearchSelection())
        if isVisible {
            let listUpdated = ProcessInfo.processInfo.systemUptime
            panel.makeFirstResponder(imagesOnly ? contentFilter : searchField)
            let focusRelease = ClipboardHistoryDiagnostics.milliseconds(from: started, to: focusReleased)
            let list = ClipboardHistoryDiagnostics.milliseconds(from: focusReleased, to: listUpdated)
            let focusRestore = ClipboardHistoryDiagnostics.milliseconds(from: listUpdated)
            let pending = pendingThumbnails.count
            let rows = filtered.count
            let searching = isFiltering
            log.notice("pane_switch_applied id=\(switchID, privacy: .public) focus_release_ms=\(focusRelease, privacy: .public) list_ms=\(list, privacy: .public) focus_restore_ms=\(focusRestore, privacy: .public) rows=\(rows, privacy: .public) pending_thumbnails=\(pending, privacy: .public) searching=\(searching, privacy: .public)")
            // The main loop becoming idle measures queued UI work, independent of the compositor.
            if let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max, { _, _ in
                let duration = ClipboardHistoryDiagnostics.milliseconds(from: started)
                log.notice("pane_switch_main_idle id=\(switchID, privacy: .public) ms=\(duration, privacy: .public)")
            }) {
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            }
        }
        return true
    }
    @objc private func changePane(_ sender: NSSegmentedControl) { _ = switchPane(Pane(rawValue: sender.selectedSegment) ?? .history) }

    func search(_ query: String) {
        pendingScroll = nil
        searchField.stringValue = query
        applyFilter(selection: defaultSearchSelection())
    }

    func show(
        snapshot: LibrarySnapshot,
        displayID: UInt32?,
        pasteFormattedByDefault: Bool,
        latestCopyTooLarge: Bool,
        editStore: ClipboardLibraryHandle? = nil,
        onPaste: @escaping (ClipboardHistoryEntry, ClipboardTextPasteStyle) -> Void,
        onSetPinned: @escaping (UUID, Bool, @escaping (Result<LibrarySnapshot, Error>) -> Void) -> Void,
        onDeleteHistory: @escaping (UUID, @escaping (Result<LibrarySnapshot, Error>) -> Void) -> Void,
        onCancel: @escaping (Bool) -> Void
    ) -> Bool {
        guard valid(snapshot) else {
            close(restorePreviousApp: false); onPasteInvalidSnapshot(); return false
        }
        if pinDraft?.route != editStore?.route { discardPinDraft() }
        self.editStore = editStore
        displaySession = UUID(); pendingMutation = nil; mutationError = nil; pendingScroll = nil; inFlightSelection = nil
        pane = .history; paneStates = [:]; scopeControl.selectedSegment = 0
        self.pasteFormattedByDefault = pasteFormattedByDefault
        self.onPaste = onPaste
        self.onSetPinned = onSetPinned
        self.onDeleteHistory = onDeleteHistory
        self.onCancel = onCancel
        pasteKeyState.reset(); paneKeyState.reset()
        contentFilter.selectedSegment = 0
        searchField.isEnabled = true
        searchField.stringValue = ""
        updateEntries(snapshot, latestCopyTooLarge: latestCopyTooLarge)
        let focusedScreen = NSScreen.screens.first(where: {
            guard let displayID else { return false }
            return ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        })
        if let screen = focusedScreen ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            panel.setContentSize(NSSize(
                width: min(800, max(480, screen.visibleFrame.width - 24)),
                height: min(panel.contentView?.bounds.height ?? 460, screen.visibleFrame.height - 24)
            ))
            panel.setFrameOrigin(NSPoint(
                x: screen.visibleFrame.midX - panel.frame.width / 2,
                y: screen.visibleFrame.midY - panel.frame.height / 2
            ))
        } else {
            panel.center()
        }
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        updateErrorLabel()
        return true
    }
    private func onPasteInvalidSnapshot() { library = .init(entries: [], historyOrder: [], pinnedOrder: []); entries = []; filtered = []; onPaste = nil; onCancel = nil; onSetPinned = nil; onDeleteHistory = nil; pasteKeyState.reset(); paneKeyState.reset() }

    func close(restorePreviousApp: Bool = true) {
        hidePinEditor()
        hideImagePreview()
        editStore = nil
        searchGeneration &+= 1
        searchTask?.cancel()
        searchTask = nil
        isFiltering = false; pendingScroll = nil; inFlightSelection = nil
        let cancel = onCancel
        onCancel = nil; onPaste = nil
        onSetPinned = nil; onDeleteHistory = nil; pendingMutation = nil
        displaySession = UUID(); paneKeyState.reset(); pasteKeyState.reset()
        panel.orderOut(nil)
        cancel?(restorePreviousApp)
    }

    func setPinEditingAvailable(_ available: Bool) {
        pinEditingAvailable = available
        updateErrorLabel()
        updatePreview()
    }

    func discardPinDraft() {
        pinDraft = nil
        hidePinEditor()
    }

    private func hidePinEditor() {
        guard editingPin else { return }
        if !pinEditor.hasMarkedText() { pinDraft?.text = pinEditor.string }
        editingPin = false
        textScroll.documentView = textPreview
        pinEditor.string = ""
        pinEditor.undoManager?.removeAllActions()
        pasteKeyState.reset()
        paneKeyState.reset()
        updatePreview()
    }

    func textDidChange(_ notification: Notification) {
        if editingPin, !pinEditor.hasMarkedText() { pinDraft?.text = pinEditor.string }
    }

    private func updateEditControls() {
        let selectedText: Bool
        if let selectedEntry, case .text = selectedEntry.content { selectedText = true }
        else { selectedText = false }
        editButton.title = text(pinDraft == nil ? "Edit content" : "Resume editing")
        editButton.isHidden = editingPin || editStore == nil || (pinDraft == nil && (pane != .pinned || !selectedText))
        editButton.isEnabled = pinEditingAvailable && pendingMutation == nil
        scopeControl.isEnabled = !editingPin
        contentFilter.isEnabled = !editingPin
        tableView.allowsInteraction = !editingPin
        searchField.isEnabled = !editingPin && !imagesOnly
        saveEditButton.isHidden = !editingPin
        cancelEditButton.isHidden = !editingPin

        if editingPin, let draft = pinDraft {
            let committed = draft.committedID != nil
            pinEditor.isEditable = !committed
            saveEditButton.isEnabled = committed || !draft.sourceMissing
            cancelEditButton.title = text(committed ? "Close" : "Cancel")
            if committed {
                saveEditButton.title = text("Refresh list")
            } else if case .text(_, let rtf, let html) = draft.source.entry.content, rtf != nil || html != nil {
                saveEditButton.title = text("Save as plain text")
            } else {
                saveEditButton.title = text("Save")
            }
        }

        let trailing = editingPin ? cancelEditButton : editButton.isHidden ? pinButton : editButton
        if footerTrailing?.secondItem !== trailing {
            footerTrailing?.isActive = false
            footerTrailing = footer.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -12)
            footerTrailing?.isActive = true
        }
    }

    @objc private func openPinEditor(_ sender: NSButton) {
        guard !editingPin, pinEditingAvailable, pendingMutation == nil, let editStore else { return }
        do {
            let resuming = pinDraft != nil
            if pinDraft == nil {
                guard pane == .pinned, let entry = selectedEntry else { return }
                let source = try editStore.pinEditSource(entry.id)
                guard case .text(let original, _, _) = source.entry.content else { return }
                pinDraft = PinDraft(route: editStore.route, source: source, text: original)
            }
            guard let draft = pinDraft, draft.route == editStore.route, switchPane(.pinned) else { return }
            if resuming, let entry = entries.first(where: { $0.id == draft.source.entry.id }) {
                revealEditedPin(entry)
            }
            pasteKeyState.reset()
            paneKeyState.reset()
            editingPin = true
            pinEditor.frame = textScroll.contentView.bounds
            pinEditor.autoresizingMask = [.width]
            pinEditor.minSize = NSSize(width: 0, height: pinEditor.frame.height)
            pinEditor.string = draft.text
            pinEditor.setSelectedRange(NSRange(location: 0, length: 0))
            textScroll.documentView = pinEditor
            mutationError = draft.committedID == nil ? nil : text("Saved. The list could not be refreshed.")
            refreshDraftSource()
            updateErrorLabel()
            updatePreview()
            if editingPin { panel.makeFirstResponder(pinEditor) }
        } catch {
            showPinEditError(error)
        }
    }

    private func refreshDraftSource() {
        guard editingPin, let draft = pinDraft, draft.committedID == nil, !draft.sourceMissing, let editStore else { return }
        do {
            if try !editStore.isPinEditCurrent(draft.source) {
                showPinEditError(ClipboardLibraryStore.StoreError.pinChanged)
            }
        } catch ClipboardLibraryStore.StoreError.staleRoute {
            discardPinDraft()
            close(restorePreviousApp: false)
        } catch {
            // A failed read does not prove the original was removed.
        }
    }

    private func finishComposition() -> Bool {
        guard pinEditor.hasMarkedText() else { return true }
        if panel.makeFirstResponder(nil), !pinEditor.hasMarkedText() { return true }
        panel.makeFirstResponder(pinEditor)
        return false
    }

    private func movePinEditFocus(backward: Bool) {
        var controls: [NSView] = [pinEditor, cancelEditButton]
        if saveEditButton.isEnabled { controls.append(saveEditButton) }
        let current = controls.firstIndex { $0 === panel.firstResponder }
        let next = current.map { ($0 + (backward ? controls.count - 1 : 1)) % controls.count }
            ?? (backward ? controls.count - 1 : 0)
        panel.makeFirstResponder(controls[next])
    }

    private func handlePinEditorShortcut(_ event: NSEvent) -> Bool {
        guard panel.firstResponder === pinEditor else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
        switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
        case ("a", .command): pinEditor.selectAll(nil)
        case ("c", .command): pinEditor.copy(nil)
        case ("x", .command) where pinEditor.isEditable: pinEditor.cut(nil)
        case ("v", .command) where pinEditor.isEditable: pinEditor.paste(nil)
        case ("z", .command) where pinEditor.isEditable: pinEditor.undoManager?.undo()
        case ("z", [.command, .shift]) where pinEditor.isEditable: pinEditor.undoManager?.redo()
        default: return false
        }
        return true
    }

    @objc private func cancelPinEdit(_ sender: NSButton) {
        guard editingPin, finishComposition() else { return }
        let needsRefresh = pinDraft?.committedID != nil
        mutationError = nil
        discardPinDraft()
        if needsRefresh {
            close()
        } else {
            updateErrorLabel()
            updatePreview()
            panel.makeFirstResponder(imagesOnly ? contentFilter : searchField)
        }
    }

    @objc private func savePinEdit(_ sender: NSButton) {
        guard editingPin, pinEditingAvailable, let draft = pinDraft,
              !draft.sourceMissing, let editStore, finishComposition() else { return }
        do {
            if let id = draft.committedID {
                finishPinSave(id: id, snapshot: try editStore.pinEditSnapshot())
                return
            }
            let value = pinEditor.string
            pinDraft?.text = value
            switch try editStore.replacePin(draft.source, with: value) {
            case .unchanged:
                cancelPinEdit(cancelEditButton)
            case .committed(let id, let snapshot):
                pinDraft?.committedID = id
                if let snapshot {
                    finishPinSave(id: id, snapshot: snapshot)
                } else {
                    showPinEditError(nil)
                }
            }
        } catch ClipboardLibraryStore.StoreError.staleRoute {
            discardPinDraft()
            close(restorePreviousApp: false)
        } catch {
            showPinEditError(error)
        }
    }

    private func finishPinSave(id: UUID, snapshot: LibrarySnapshot) {
        guard valid(snapshot) else { showPinEditError(nil); return }
        let edited = snapshot.pinnedOrder.contains(id) ? snapshot.entries.first { $0.id == id } : nil
        mutationError = edited == nil ? text("The edited item is no longer pinned.") : nil
        discardPinDraft()
        library = snapshot
        loadPaneEntries()
        updateErrorLabel()
        if let edited { revealEditedPin(edited) }
        else { applyFilter(selection: .none) }
        panel.makeFirstResponder(imagesOnly ? contentFilter : searchField)
    }

    private func revealEditedPin(_ entry: ClipboardHistoryEntry) {
        if imagesOnly { contentFilter.selectedSegment = 0 }
        let query = effectiveQuery
        if !query.isEmpty,
           case .text(let plain, _, _) = entry.content, !plain.localizedCaseInsensitiveContains(query) {
            searchField.stringValue = ""
        }
        applyFilter(selection: .id(entry.id))
    }

    private func showPinEditError(_ error: Error?) {
        let message: String
        if pinDraft?.committedID != nil {
            message = "Saved. The list could not be refreshed."
        } else {
            switch error as? ClipboardLibraryStore.StoreError {
            case .pinChanged:
                pinDraft?.sourceMissing = true
                message = "The original is no longer pinned."
            case .duplicatePin:
                message = "This text is already pinned."
            case .emptyPinText:
                message = "Enter some text before saving."
            case .pinLimit:
                message = "This edit exceeds the pinboard size limit."
            default:
                message = "Could not save the edited text."
            }
        }
        mutationError = text(message)
        updateErrorLabel()
        updatePreview()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filtered.indices.contains(row) else { return nil }
        let entry = filtered[row]
        let identifier = NSUserInterfaceItemIdentifier("clipboard.history.row")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? ClipboardHistoryCellView
            ?? ClipboardHistoryCellView()
        if cell.textField == nil {
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyDown
            icon.setAccessibilityElement(false)
            cell.addSubview(icon)
            let label = NSTextField(labelWithString: "")
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingTail
            label.usesSingleLineMode = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.addSubview(label)
            let pin = NSImageView(image: NSImage(systemSymbolName: "pin.fill", accessibilityDescription: text("Pinned")) ?? NSImage())
            pin.identifier = .init("clipboard.row.pin"); pin.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(pin)
            NSLayoutConstraint.activate([
                pin.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 28),
                pin.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -5),
                pin.widthAnchor.constraint(equalToConstant: 10), pin.heightAnchor.constraint(equalToConstant: 10),
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 26),
                icon.heightAnchor.constraint(equalToConstant: 26),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            label.font = .systemFont(ofSize: 13, weight: .medium)
            cell.imageView = icon
            cell.textField = label
            cell.identifier = identifier
        }
        cell.entryID = entry.id
        cell.subviews.first { $0.identifier?.rawValue == "clipboard.row.pin" }?.isHidden = !library.pinnedOrder.contains(entry.id)
        switch entry.content {
        case .text(let plain, _, _):
            cell.imageView?.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
            let summary = plain.prefix(Self.textRowCharacterLimit)
            let singleLine = String(summary).replacingOccurrences(of: "\n", with: " ")
            cell.textField?.stringValue = summary.endIndex == plain.endIndex ? singleLine : singleLine + "…"
        case .image(let data, _):
            cell.imageView?.image = rowThumbnail(for: entry.id, data: data)
            cell.textField?.stringValue = text("Image")
        }
        return cell
    }

    private func rowThumbnail(for id: UUID, data: Data) -> NSImage? {
        if let thumbnail = thumbnails.object(forKey: id as NSUUID) { return thumbnail }
        if pendingThumbnails.insert(id).inserted {
            thumbnailQueue.addOperation { [weak self] in
                let thumbnail = Self.decodeThumbnail(data, maxPixelSize: 52)
                DispatchQueue.main.async { [weak self] in
                    self?.installThumbnail(thumbnail, for: id)
                }
            }
        }
        return thumbnailPlaceholder
    }

    private nonisolated static func decodeThumbnail(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary)
    }

    private func installThumbnail(_ image: CGImage?, for id: UUID) {
        pendingThumbnails.remove(id)
        guard let thumbnail = image.map({ NSImage(cgImage: $0, size: .zero) }) ?? thumbnailPlaceholder else { return }
        thumbnails.setObject(thumbnail, forKey: id as NSUUID)
        tableView.enumerateAvailableRowViews { rowView, _ in
            guard let cell = rowView.view(atColumn: 0) as? ClipboardHistoryCellView, cell.entryID == id else { return }
            cell.imageView?.image = thumbnail
        }
    }

    private func showImagePreview(for id: UUID, data: Data) {
        imagePreview.isHidden = false
        guard previewEntryID != id else { return }
        previewEntryID = id
        previewQueue.cancelAllOperations()
        if let cached = previewImages.object(forKey: id as NSUUID) {
            imagePreview.image = cached
            return
        }

        imagePreview.image = thumbnailPlaceholder
        let started = ProcessInfo.processInfo.systemUptime
        previewQueue.addOperation { [weak self] in
            // The preview is under 500 pt on the widest panel.
            let image = Self.decodeThumbnail(data, maxPixelSize: 1024)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let preview = image.map { NSImage(cgImage: $0, size: .zero) } ?? self.thumbnailPlaceholder
                if let preview { self.previewImages.setObject(preview, forKey: id as NSUUID) }
                guard self.previewEntryID == id else { return }
                self.imagePreview.image = preview
                if self.panel.isVisible {
                    let duration = ClipboardHistoryDiagnostics.milliseconds(from: started)
                    ClipboardHistoryDiagnostics.log.notice("image_preview_ready ms=\(duration, privacy: .public)")
                }
            }
        }
    }

    private func hideImagePreview() {
        imagePreview.isHidden = true
        if previewEntryID != nil {
            previewEntryID = nil
            previewQueue.cancelAllOperations()
            imagePreview.image = nil
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updatePreview()
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ClipboardHistoryRowView()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard !editingPin else { return }
        applyFilter(selection: defaultSearchSelection(), debounce: true)
    }

    @objc private func changeContentFilter(_ sender: NSSegmentedControl) {
        guard !editingPin else { return }
        let selectedID = selectedEntry?.id
        panel.endEditing(for: searchField)
        pasteKeyState.reset()
        searchField.isEnabled = !imagesOnly
        applyFilter(selection: selectedID.map(SelectionTarget.id) ?? defaultSearchSelection())
        panel.makeFirstResponder(imagesOnly ? contentFilter : searchField)
    }

    private func defaultSearchSelection() -> SelectionTarget {
        preventsAutomaticSelection ? .none : .first
    }

    func windowDidResignKey(_ notification: Notification) {
        close(restorePreviousApp: false)
    }

    func windowDidResize(_ notification: Notification) {
        panel.contentView?.layoutSubtreeIfNeeded()
        let width = listScroll.contentSize.width
        if width > 0 { tableView.tableColumns.first?.width = width }
    }

    private func buildContent() {
        let root = NSVisualEffectView()
        root.material = .underWindowBackground
        root.blendingMode = .withinWindow
        root.state = .active
        panel.contentView = root

        func separator() -> NSBox {
            let view = NSBox()
            view.boxType = .separator
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            return view
        }
        let searchSeparator = separator()
        let columnSeparator = separator()
        let footerSeparator = separator()

        searchField.placeholderString = text("Search copied text…")
        searchField.delegate = self
        searchField.setAccessibilityLabel(text("Search copied text"))
        searchField.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(searchField)
        scopeControl.segmentCount = 2; scopeControl.segmentDistribution = .fillEqually
        scopeControl.setLabel(text("Recent history ⌘1"), forSegment: 0)
        scopeControl.setLabel(text("Pinboard ⌘2"), forSegment: 1)
        scopeControl.selectedSegment = 0; scopeControl.trackingMode = .selectOne
        scopeControl.identifier = .init("clipboard.history.scope")
        scopeControl.target = self; scopeControl.action = #selector(changePane(_:))
        scopeControl.setAccessibilityLabel(text("Clipboard library"))
        scopeControl.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(scopeControl)

        contentFilter.identifier = .init("clipboard.history.contentFilter")
        contentFilter.segmentCount = 2
        contentFilter.segmentDistribution = .fillEqually
        if #available(macOS 26.0, *) { contentFilter.borderShape = .capsule }
        contentFilter.setLabel(text("All"), forSegment: 0)
        contentFilter.setLabel(text("Images"), forSegment: 1)
        contentFilter.trackingMode = .selectOne
        contentFilter.selectedSegment = 0
        contentFilter.target = self
        contentFilter.action = #selector(changeContentFilter(_:))
        contentFilter.setAccessibilityLabel(text("Clipboard content filter"))
        contentFilter.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentFilter)
        searchField.toolTip = text("Text search is available in All")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("clipboard.history.content"))
        column.width = 260
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.headerView = nil
        tableView.rowHeight = 38
        tableView.selectionHighlightStyle = .regular
        tableView.backgroundColor = .clear
        tableView.delegate = self
        tableView.dataSource = self
        tableView.target = self
        tableView.doubleAction = #selector(doubleClick(_:))
        tableView.setAccessibilityLabel(text("Clipboard entries"))
        listScroll.documentView = tableView
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.drawsBackground = false
        listScroll.borderType = .noBorder
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(listScroll)

        textPreview.isEditable = false
        textPreview.isSelectable = true
        textPreview.drawsBackground = false
        textPreview.font = .systemFont(ofSize: 14)
        textPreview.textContainerInset = NSSize(width: 8, height: 8)
        textPreview.setAccessibilityLabel(text("Copied text preview"))
        textScroll.documentView = textPreview
        textScroll.hasVerticalScroller = true
        textScroll.autohidesScrollers = true
        textScroll.drawsBackground = false
        textScroll.borderType = .noBorder
        textScroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(textScroll)

        pinEditor.identifier = .init("clipboard.history.pinEditor")
        pinEditor.setAccessibilityLabel(text("Pinned text"))
        pinEditor.isRichText = false
        pinEditor.isAutomaticQuoteSubstitutionEnabled = false
        pinEditor.isAutomaticDashSubstitutionEnabled = false
        pinEditor.allowsUndo = true
        pinEditor.drawsBackground = false
        pinEditor.font = textPreview.font
        pinEditor.textContainerInset = textPreview.textContainerInset
        pinEditor.isHorizontallyResizable = false
        pinEditor.isVerticallyResizable = true
        pinEditor.textContainer?.widthTracksTextView = true
        pinEditor.delegate = self

        imagePreview.imageScaling = .scaleProportionallyUpOrDown
        imagePreview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imagePreview.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imagePreview.setAccessibilityLabel(text("Copied image preview"))
        imagePreview.translatesAutoresizingMaskIntoConstraints = false
        imagePreview.isHidden = true
        root.addSubview(imagePreview)

        emptyStateLabel.alignment = .center
        emptyStateLabel.font = .systemFont(ofSize: 13)
        emptyStateLabel.textColor = .secondaryLabelColor
        emptyStateLabel.lineBreakMode = .byWordWrapping
        emptyStateLabel.maximumNumberOfLines = 0
        emptyStateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        emptyStateLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(emptyStateLabel)

        previousAttempt.font = .systemFont(ofSize: 11)
        previousAttempt.textColor = .secondaryLabelColor
        previousAttempt.lineBreakMode = .byTruncatingTail
        previousAttempt.usesSingleLineMode = false
        previousAttempt.maximumNumberOfLines = 2
        previousAttempt.translatesAutoresizingMaskIntoConstraints = false
        previousAttempt.isHidden = true
        root.addSubview(previousAttempt)
        previousAttemptHeight = previousAttempt.heightAnchor.constraint(equalToConstant: 0)

        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .secondaryLabelColor
        footer.lineBreakMode = .byTruncatingTail
        footer.usesSingleLineMode = true
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footer)

        deleteButton.title = text("Delete history item")
        deleteButton.isBordered = false
        deleteButton.font = .systemFont(ofSize: 11)
        deleteButton.contentTintColor = .secondaryLabelColor
        deleteButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        deleteButton.target = self
        deleteButton.action = #selector(deleteSelected(_:))
        deleteButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(deleteButton)
        pinButton.identifier = .init("clipboard.history.pin")
        pinButton.title = text("Pin to pinboard"); pinButton.isBordered = false
        pinButton.font = .systemFont(ofSize: 11); pinButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        pinButton.target = self; pinButton.action = #selector(changePin(_:))
        pinButton.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(pinButton)

        editButton.identifier = .init("clipboard.history.editPin")
        editButton.action = #selector(openPinEditor(_:))
        cancelEditButton.identifier = .init("clipboard.history.cancelPinEdit")
        cancelEditButton.action = #selector(cancelPinEdit(_:))
        saveEditButton.identifier = .init("clipboard.history.savePinEdit")
        saveEditButton.action = #selector(savePinEdit(_:))
        for button in [editButton, cancelEditButton, saveEditButton] {
            button.target = self
            button.controlSize = .small
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.isHidden = true
            root.addSubview(button)
        }

        NSLayoutConstraint.activate([
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: contentFilter.leadingAnchor, constant: -12),
            scopeControl.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            scopeControl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scopeControl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scopeControl.heightAnchor.constraint(equalToConstant: 36),
            searchField.topAnchor.constraint(equalTo: scopeControl.bottomAnchor, constant: 8),
            searchField.heightAnchor.constraint(equalToConstant: 32),
            contentFilter.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            contentFilter.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            contentFilter.widthAnchor.constraint(equalToConstant: 140),
            searchSeparator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            searchSeparator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            searchSeparator.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            searchSeparator.heightAnchor.constraint(equalToConstant: 1),
            listScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            listScroll.topAnchor.constraint(equalTo: searchSeparator.bottomAnchor, constant: 6),
            listScroll.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor, constant: -6),
            listScroll.widthAnchor.constraint(equalTo: root.widthAnchor, multiplier: 0.38),
            columnSeparator.leadingAnchor.constraint(equalTo: listScroll.trailingAnchor, constant: 10),
            columnSeparator.topAnchor.constraint(equalTo: searchSeparator.bottomAnchor),
            columnSeparator.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor),
            columnSeparator.widthAnchor.constraint(equalToConstant: 1),
            textScroll.leadingAnchor.constraint(equalTo: columnSeparator.trailingAnchor, constant: 12),
            textScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            textScroll.topAnchor.constraint(equalTo: listScroll.topAnchor),
            textScroll.bottomAnchor.constraint(equalTo: listScroll.bottomAnchor),
            imagePreview.leadingAnchor.constraint(equalTo: textScroll.leadingAnchor),
            imagePreview.trailingAnchor.constraint(equalTo: textScroll.trailingAnchor),
            imagePreview.topAnchor.constraint(equalTo: textScroll.topAnchor),
            imagePreview.bottomAnchor.constraint(equalTo: textScroll.bottomAnchor),
            emptyStateLabel.centerXAnchor.constraint(equalTo: textScroll.centerXAnchor),
            emptyStateLabel.centerYAnchor.constraint(equalTo: textScroll.centerYAnchor),
            emptyStateLabel.widthAnchor.constraint(equalTo: textScroll.widthAnchor, constant: -32),
            footerSeparator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerSeparator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerSeparator.topAnchor.constraint(equalTo: previousAttempt.topAnchor, constant: -10),
            previousAttempt.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            previousAttempt.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            previousAttempt.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -4),
            previousAttemptHeight,
            footerSeparator.heightAnchor.constraint(equalToConstant: 1),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            footer.bottomAnchor.constraint(equalTo: root.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            footer.heightAnchor.constraint(equalToConstant: 18),
            pinButton.trailingAnchor.constraint(equalTo: deleteButton.leadingAnchor, constant: -8),
            pinButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            deleteButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            deleteButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            editButton.trailingAnchor.constraint(equalTo: pinButton.leadingAnchor, constant: -8),
            editButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            saveEditButton.trailingAnchor.constraint(equalTo: deleteButton.trailingAnchor),
            saveEditButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            cancelEditButton.trailingAnchor.constraint(equalTo: saveEditButton.leadingAnchor, constant: -8),
            cancelEditButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])
        updateEditControls()
    }

    private func applyFilter(selection: SelectionTarget, debounce: Bool = false) {
        inFlightSelection = selection
        searchGeneration &+= 1
        let generation = searchGeneration
        searchTask?.cancel()
        searchTask = nil
        if imagesOnly {
            isFiltering = false
            finishFilter(entries.filter {
                if case .image = $0.content { return true }
                return false
            }, selection: selection)
            return
        }
        let query = effectiveQuery
        guard !query.isEmpty else {
            isFiltering = false
            finishFilter(entries, selection: selection)
            return
        }
        let candidates = entries.compactMap { entry -> SearchCandidate? in
            guard case .text(let plain, _, _) = entry.content else { return nil }
            return SearchCandidate(id: entry.id, text: plain)
        }
        let bytes = candidates.reduce(0) { $0 + $1.text.utf8.count }
        if bytes <= Self.backgroundSearchThreshold {
            isFiltering = false
            let matching = Set(candidates.filter { $0.text.localizedCaseInsensitiveContains(query) }.map(\.id))
            finishFilter(entries.filter { matching.contains($0.id) }, selection: selection)
            return
        }

        isFiltering = true
        let started = ProcessInfo.processInfo.systemUptime
        filtered = []
        tableView.reloadData()
        updatePreview()
        searchTask = Task.detached(priority: .userInitiated) { [candidates, query, selection, generation, debounce, weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled else { return }
            var matching = Set<UUID>()
            for candidate in candidates {
                if Task.isCancelled { return }
                if candidate.text.localizedCaseInsensitiveContains(query) { matching.insert(candidate.id) }
            }
            await MainActor.run { [weak self] in
                guard let self, self.searchGeneration == generation else { return }
                self.searchTask = nil
                self.isFiltering = false
                self.finishFilter(self.entries.filter { matching.contains($0.id) }, selection: selection)
                if self.panel.isVisible {
                    let duration = ClipboardHistoryDiagnostics.milliseconds(from: started)
                    let rows = self.filtered.count
                    ClipboardHistoryDiagnostics.log.notice("background_search_applied ms=\(duration, privacy: .public) rows=\(rows, privacy: .public)")
                }
            }
        }
    }

    private func finishFilter(_ results: [ClipboardHistoryEntry], selection: SelectionTarget) {
        defer { inFlightSelection = nil; pendingScroll = nil }
        filtered = results
        tableView.reloadData()
        if !filtered.isEmpty {
            let row: Int
            switch selection {
            case .none:
                tableView.deselectAll(nil)
                updatePreview()
                return
            case .first:
                row = 0
            case .id(let id):
                if preventsAutomaticSelection && !filtered.contains(where: { $0.id == id }) {
                    tableView.deselectAll(nil)
                    updatePreview()
                    return
                }
                row = filtered.firstIndex(where: { $0.id == id }) ?? 0
            case .preserving(let id, let previous):
                if let id, let found = filtered.firstIndex(where: { $0.id == id }) { row = found }
                else if preventsAutomaticSelection { tableView.deselectAll(nil); updatePreview(); return }
                else { row = max(0, min(previous, filtered.count - 1)) }
            case .row(let previous):
                row = max(0, min(previous, filtered.count - 1))
            }
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            tableView.scrollRowToVisible(row)
        } else {
            tableView.deselectAll(nil)
        }
        if let point = pendingScroll {
            pendingScroll = nil
            listScroll.contentView.scroll(to: point); listScroll.reflectScrolledClipView(listScroll.contentView)
            if tableView.selectedRow >= 0 && !tableView.visibleRect.intersects(tableView.rect(ofRow: tableView.selectedRow)) {
                tableView.scrollRowToVisible(tableView.selectedRow)
            }
        }
        updatePreview()
    }

    private func updatePreview() {
        updateEditControls()
        if editingPin, let draft = pinDraft {
            pinButton.isHidden = true
            deleteButton.isHidden = true
            hideImagePreview()
            emptyStateLabel.isHidden = true
            textScroll.isHidden = false
            if case .text(_, let rtf, let html) = draft.source.entry.content, rtf != nil || html != nil,
               draft.committedID == nil {
                footer.stringValue = text("Text formatting will be removed.")
            } else {
                footer.stringValue = ""
            }
            return
        }
        pinButton.isHidden = false
        guard filtered.indices.contains(tableView.selectedRow) else {
            deleteButton.isEnabled = false; pinButton.isEnabled = false; deleteButton.isHidden = pane == .pinned
            footer.stringValue = ""
            hideImagePreview()
            textScroll.isHidden = true
            textPreview.string = pane == .pinned && entries.isEmpty ? text("Pinboard is empty. Pin an item from recent history.") : isFiltering
                ? text("Searching copied text…")
                : preventsAutomaticSelection
                    ? text("The latest copy exceeded the 10 MiB item limit and was not saved. Select another item from the list.")
                    : entries.isEmpty
                        ? text("No copied items yet")
                        : imagesOnly
                            ? text("No saved images")
                        : text("No search results")
            emptyStateLabel.stringValue = textPreview.string
            emptyStateLabel.isHidden = false
            return
        }
        deleteButton.isHidden = pane == .pinned
        deleteButton.isEnabled = pendingMutation == nil; pinButton.isEnabled = pendingMutation == nil
        let entry = filtered[tableView.selectedRow]
        let pinned = library.pinnedOrder.contains(entry.id)
        pinButton.title = text(pinned ? "Unpin" : "Pin to pinboard")
        emptyStateLabel.isHidden = true
        switch entry.content {
        case .text(let plain, _, _):
            footer.stringValue = pasteFormattedByDefault
                ? text("Paste formatted ↵  ·  Plain ⇧↵")
                : text("Paste plain ↵  ·  Formatted ⇧↵")
            hideImagePreview()
            textScroll.isHidden = false
            let preview = plain.prefix(Self.textPreviewCharacterLimit)
            textPreview.string = preview.endIndex == plain.endIndex ? plain : "\(preview)\n…"
        case .image(let data, _):
            footer.stringValue = text("Paste image ↵")
            showImagePreview(for: entry.id, data: data)
            textScroll.isHidden = true
        }
    }

    func handleKey(_ event: NSEvent) -> NSEvent? {
        guard panel.isVisible else { return event }
        if event.type == .keyDown, event.charactersIgnoringModifiers == ",",
           event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
           let onOpenSettings {
            if !event.isARepeat, !editingPin || finishComposition() {
                close(restorePreviousApp: false)
                onOpenSettings()
            }
            return nil
        }
        if editingPin {
            guard event.type == .keyDown, !pinEditor.hasMarkedText() else { return event }
            if handlePinEditorShortcut(event) { return nil }
            if event.keyCode == 49,
               let button = panel.firstResponder as? NSButton, button === cancelEditButton || button === saveEditButton,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                if !event.isARepeat, button.isEnabled { button.performClick(nil) }
                return nil
            }
            if event.keyCode == 53 {
                cancelPinEdit(cancelEditButton)
                return nil
            }
            if event.keyCode == 48,
               event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                movePinEditFocus(backward: event.modifierFlags.contains(.shift))
                return nil
            }
            return event
        }
        let command = paneKeyState.handle(event)
        if let target = command.pane, !switchPane(target) { paneKeyState.reject(event.keyCode); return event }
        if command.consumed { return nil }
        if event.type == .keyDown,
           let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() {
            return event
        }
        let pasteKey = pasteKeyState.handle(
            type: event.type,
            keyCode: event.keyCode,
            isRepeat: event.isARepeat,
            shiftHeld: event.modifierFlags.contains(.shift)
        )
        if let reverseStyle = pasteKey.reverseStyle {
            paste(reverseStyle: reverseStyle)
        }
        if pasteKey.consumed { return nil }
        guard event.type == .keyDown else { return event }
        switch event.keyCode {
        case 53:
            close()
            return nil
        case 125, 126:
            guard !filtered.isEmpty else { return nil }
            let delta = event.keyCode == 125 ? 1 : -1
            let next = min(max(tableView.selectedRow + delta, 0), filtered.count - 1)
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
            return nil
        default:
            return event
        }
    }

    @objc private func doubleClick(_ sender: NSTableView) {
        guard !editingPin else { return }
        pasteKeyState.reset()
        paste(reverseStyle: false)
    }

    @objc private func deleteSelected(_ sender: NSButton) {
        guard !editingPin, pane == .history, let entry = selectedEntry, let action = onDeleteHistory else { return }
        mutate { completion in action(entry.id, completion) }
    }
    @objc private func changePin(_ sender: NSButton) {
        guard !editingPin, let entry = selectedEntry, let action = onSetPinned else { return }
        let desired = !library.pinnedOrder.contains(entry.id)
        mutate { completion in action(entry.id, desired, completion) }
    }
    private func mutate(_ action: (@escaping (Result<LibrarySnapshot, Error>) -> Void) -> Void) {
        guard pendingMutation == nil else { return }
        let request = UUID(), session = displaySession
        pendingMutation = request; mutationError = nil; updateErrorLabel(); updatePreview()
        action { [weak self] result in
            guard let self, self.displaySession == session, self.pendingMutation == request else { return }
            self.pendingMutation = nil
            switch result {
            case .success(let snapshot): self.refreshPreservingSelection(snapshot, latestCopyTooLarge: self.latestCopyTooLarge)
            case .failure: self.mutationError = self.text("Could not update clipboard library.")
            }
            self.updateErrorLabel(); self.updatePreview()
        }
    }

    private func paste(reverseStyle: Bool) {
        guard filtered.indices.contains(tableView.selectedRow) else { return }
        searchGeneration &+= 1; searchTask?.cancel(); searchTask = nil
        isFiltering = false; pendingScroll = nil; inFlightSelection = nil
        pasteKeyState.reset()
        let entry = filtered[tableView.selectedRow]
        let formatted = pasteFormattedByDefault != reverseStyle
        let action = onPaste
        pasteScreen = panel.screen
        onCancel = nil
        onSetPinned = nil; onDeleteHistory = nil; pendingMutation = nil; displaySession = UUID(); paneKeyState.reset()
        onPaste = nil
        panel.orderOut(nil)
        action?(entry, formatted ? .formatted : .plain)
    }
}
