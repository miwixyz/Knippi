// App/Sources/Capture/CaptureCoordinator.swift
import AppKit
import CoreImage
import Observation
import os
import UserNotifications
import AnnotationKit
import CaptureKit
import OCRKit
import SharedKit
import ShareKit

@MainActor
@Observable
final class CaptureCoordinator {
    private let settings: AppSettings
    private var overlayWindows: [CaptureOverlayWindow] = []
    private var isSelectionFlowStarting = false
    private var pendingSelectionWorkItem: DispatchWorkItem?
    /// Stack of active preview windows:
    /// - `[0]` is the OLDEST preview, anchored at the bottom-left primary slot
    /// - `[N]` is the NEWEST preview, sitting at the top of the visual stack
    /// - New captures append to the end, growing the stack upward
    /// - When the stack overflows, `[0]` (the oldest) slides off-screen to
    ///   the left and the rest shift down one slot
    private var quickAccessWindows: [QuickAccessWindow] = []
    /// Brings back the last Quick Access screenshot that was closed, timed out or pushed out of the stack.
    /// ponytail: only the last one, so at most one extra screenshot is kept in memory.
    private var reopenLastClosedQuickAccess: (() -> Void)?
    /// Maximum previews kept on-screen. Oldest is evicted when exceeded.
    private let maxQuickAccessStackSize = 5
    private var quickAccessPreviewWindow: QuickAccessPreviewWindow?
    private(set) var annotationWindow: AnnotationEditorWindow?
    private var inlineAnnotationWindow: InlineAnnotationEditorWindow?
    private var allInOneToolbarWindow: CaptureAllInOneToolbarWindow?
    private var pinnedControllers: [PinnedScreenshotController] = []
    /// Opaque freeze-screen windows (one per display) that replace the live desktop
    private var freezeWindows: [NSWindow] = []
    private var scrollCaptureController: ScrollCaptureController?
    private var scrollCaptureOverlay: ScrollCaptureOverlay?
    private var selfTimerHUD: SelfTimerHUD?
    private var toastWindow: ToastWindow?
    /// The last capture put on the clipboard and the clipboard's change count right after.
    /// Lets an editor save swap in the edited (e.g. redacted) image while nothing else was copied since.
    private var lastCaptureClipboardCopy: (image: CGImage, pasteboard: NSPasteboard, changeCount: Int)?

    var isCaptureSelectionActive: Bool {
        isSelectionFlowStarting
            || !overlayWindows.isEmpty
            || allInOneToolbarWindow != nil
            || selfTimerHUD != nil
            || scrollCaptureOverlay != nil
    }

    var ocrCoordinator: OCRCoordinator?
    var recordingCoordinator: RecordingCoordinator?
    var shareCoordinator: ShareCoordinator?
    /// Rebuilds the share coordinator from settings + Keychain. Used when Cloud Share is set up
    /// but the coordinator is nil, e.g. the Keychain was locked at launch: before, sharing then
    /// stayed dead with "not configured" until the next launch (audit P5, 21.11.).
    var rebuildShareCoordinator: (() -> ShareCoordinator?)?

    /// The share coordinator, rebuilt once if Cloud Share is configured but it is missing.
    private func availableShareCoordinator() -> ShareCoordinator? {
        if shareCoordinator == nil, settings.isCloudShareConfigured {
            shareCoordinator = rebuildShareCoordinator?()
        }
        return shareCoordinator
    }

    /// Cloud Share was used before it was set up: say so and open the settings on its tab.
    private func showCloudShareNotSetUp() {
        showToast(
            String(localized: "Cloud Share is not set up yet. Set it up in Settings → Cloud Share."),
            icon: "exclamationmark.triangle.fill",
            iconColor: .systemOrange
        )
        NotificationCenter.default.post(name: .openScreenshotSettings, object: PreferencesTab.cloudShare)
    }

    /// Cloud Share is configured, but its credentials can't be read right now.
    private func showCloudCredentialsUnreadable() {
        Self.postNotification(
            title: String(localized: "Cloud share failed"),
            body: String(localized: "Knippi can't read the Cloud Share credentials from the Keychain. Unlock the Keychain or set up Cloud Share again.")
        )
    }

    /// Post-capture action override. When set, ignores Settings toggles.
    private(set) var pendingAction: PostCaptureAction = .default
    private var pendingSourceApplication: SourceApplication?

    private struct SourceApplication: Sendable {
        let name: String?
        let bundleIdentifier: String?
    }

    /// User's answer to the "Overwrite Original" / "Save as New Copy" prompt
    /// shown when saving a file opened from disk (see `handleOpenedFileSave`).
    enum OpenedImageSaveChoice {
        case overwrite
        case saveAsCopy
        case cancel
    }

    enum PostCaptureAction {
        case `default`    // Use Settings (Show Preview / Copy / Auto Save)
        case clipboard    // Copy to clipboard only, no preview
        case annotate     // Open the full annotation editor directly
        case inlineAnnotate // Open the All-in-One inline annotation editor
        case ocr          // Open visual OCR directly
        case pin          // Pin selected capture to screen
        case save         // Save to file only, no preview
        case share        // Upload to cloud, skip Quick Access

        var playsShutterSound: Bool {
            switch self {
            case .annotate, .inlineAnnotate:
                false
            case .default, .clipboard, .ocr, .pin, .save, .share:
                true
            }
        }
    }

    init(settings: AppSettings) {
        self.settings = settings
    }

    private func rememberSourceApplication() {
        pendingSourceApplication = currentSourceApplication()
    }

    private func currentSourceApplication() -> SourceApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.bundleIdentifier == Bundle.main.bundleIdentifier {
            return nil
        }

        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleIdentifier = app.bundleIdentifier
        guard !(name?.isEmpty ?? true) || bundleIdentifier != nil else { return nil }
        return SourceApplication(name: name, bundleIdentifier: bundleIdentifier)
    }

    private func captureResultWithPendingSource(_ result: CaptureResult) -> CaptureResult {
        defer { pendingSourceApplication = nil }
        guard let source = pendingSourceApplication,
              result.appName == nil || result.appBundleIdentifier == nil else {
            return result
        }

        return CaptureResult(
            image: result.image,
            mode: result.mode,
            captureRect: result.captureRect,
            windowName: result.windowName,
            appName: result.appName ?? source.name,
            appBundleIdentifier: result.appBundleIdentifier ?? source.bundleIdentifier,
            timestamp: result.timestamp,
            displayID: result.displayID
        )
    }

    private func timestampedResultIfNeeded(_ result: CaptureResult) -> CaptureResult {
        let options = settings.screenshotTimestampOptions
        guard options.isEnabled,
              let image = ScreenshotTimestampRenderer.render(
                image: result.image,
                date: result.timestamp,
                options: options
              ) else {
            return result
        }

        return CaptureResult(
            image: image,
            mode: result.mode,
            captureRect: result.captureRect,
            windowName: result.windowName,
            appName: result.appName,
            appBundleIdentifier: result.appBundleIdentifier,
            timestamp: result.timestamp,
            displayID: result.displayID
        )
    }

    private func beautifiedResultIfNeeded(_ result: CaptureResult, action: PostCaptureAction) -> CaptureResult {
        // Editors start from the plain capture so Beautify stays adjustable there.
        guard settings.autoBeautifyScreenshots,
              ![.pin, .ocr, .annotate, .inlineAnnotate].contains(action) else { return result }
        var style = BeautifySettings.saved(settings: settings)
        style.isEnabled = true
        guard let beautified = BeautifyRenderer.render(image: result.image, settings: style) else { return result }
        if let warning = beautified.warning { AnnotationEditorView.showBeautifyWarning(warning) }
        let image = beautified.image

        return CaptureResult(
            image: image,
            mode: result.mode,
            captureRect: result.captureRect,
            windowName: result.windowName,
            appName: result.appName,
            appBundleIdentifier: result.appBundleIdentifier,
            timestamp: result.timestamp,
            displayID: result.displayID
        )
    }

    func captureArea() {
        startAreaCapture(action: .default)
    }

    func captureAreaToClipboard() {
        startAreaCapture(action: .clipboard)
    }

    func captureAreaAndAnnotate() {
        startAreaCapture(action: .annotate)
    }

    func captureAreaAndPin() {
        startAreaCapture(action: .pin)
    }

    // MARK: - Colour Picker

    /// Freeze all displays and let the user pick one pixel's colour with the loupe.
    func pickColor() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        scheduleSelectionStart { [weak self] in
            self?.showColorPickerOverlay()
        }
    }

    /// Copies `color` in the chosen format, remembers it and confirms with a toast.
    func copyColor(_ color: SharedKit.RGBColor) {
        let value = settings.colorFormat.string(for: color)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
        var recent = settings.recentColors
        recent.add(color)
        settings.recentColors = recent
        showToast(String(localized: "\(value) copied"), icon: "eyedropper")
    }

    private func showColorPickerOverlay() {
        dismissOverlay(notifyingCaptureEnd: false)
        let frozenScreens = captureFrozenScreens()
        NotificationCenter.default.post(name: .knippiCaptureDidFreezeDesktop, object: nil)
        guard !frozenScreens.isEmpty else {
            dismissOverlay()
            if !CGPreflightScreenCaptureAccess() {
                CapturePermissionNotice.show()
                return
            }
            showToast(
                String(localized: "Could not read the screen"),
                icon: "exclamationmark.triangle",
                iconColor: .systemYellow
            )
            return
        }
        showFreezeWindows(frozenScreens)
        // One overlay per display, each sampling its own frozen image, so the
        // colour always comes from the display under the pointer.
        for (screen, frozenImage) in frozenScreens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                presetsDisabled: true,
                allowsMultiWindowSelection: false
            )
            overlay.setFrozenBackground(frozenImage)
            overlay.onColorPicked = { [weak self] color in
                guard let self else { return }
                self.dismissOverlay()
                self.copyColor(color)
            }
            overlay.onCancelled = { [weak self] in
                self?.dismissOverlay()
            }
            overlay.activate(mode: .colorPicker)
            overlayWindows.append(overlay)
        }
        // Make the overlay under the pointer key so Return/arrows land there.
        let mouse = NSEvent.mouseLocation
        if let target = overlayWindows.first(where: { $0.frame.contains(mouse) }) {
            target.makeKey()
        }
    }

    func pinFromClipboard(pasteboard: NSPasteboard = .general) {
        let screen = NSScreen.screens.first {
            NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
        } ?? NSScreen.main

        switch ClipboardPinContentReader.render(
            from: pasteboard,
            visibleFrame: screen?.visibleFrame
        ) {
        case let .image(image):
            pinRenderedImage(
                image,
                anchor: screen?.frame,
                sourceAppName: String(localized: "Clipboard"),
                activatesApp: false
            )
        case .tooLarge:
            showToast(
                String(localized: "Clipboard content is too large to pin"),
                icon: "exclamationmark.triangle",
                iconColor: .systemYellow
            )
        case .unsupported:
            showToast(
                String(localized: "No supported content found on clipboard"),
                icon: "doc.on.clipboard",
                iconColor: .systemYellow
            )
        }
    }

    func editClipboardImage() {
        guard let image = ClipboardImageReader.image() else {
            showToast(
                String(localized: "No image found on clipboard"),
                icon: "photo.on.rectangle.angled",
                iconColor: .systemYellow
            )
            return
        }

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            appName: String(localized: "Clipboard"),
            displayID: screen?.displayID ?? CGMainDisplayID()
        )
        openAnnotationEditor(result, anchorScreen: screen)
    }

    /// Test seam — injected by tests so no real NSOpenPanel appears.
    var openPanelURLsProvider: (() -> [URL])?

    @discardableResult
    func openImageFiles(_ urls: [URL]) -> Bool {
        let candidates = urls.filter(ImageFileReader.isSupported)
        guard let (url, image) = candidates.lazy
            .compactMap({ candidateURL in ImageFileReader.image(at: candidateURL).map { (candidateURL, $0) } })
            .first
        else {
            if !urls.isEmpty {
                showToast(
                    String(localized: "Couldn't open image"),
                    icon: "photo.on.rectangle.angled",
                    iconColor: .systemYellow
                )
            }
            return false
        }

        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let result = CaptureResult(
            image: image,
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: image.width, height: image.height),
            appName: url.deletingPathExtension().lastPathComponent,
            displayID: screen?.displayID ?? CGMainDisplayID()
        )

        if candidates.count > 1 {
            showToast(
                String(localized: "Opened 1 of \(candidates.count) images"),
                icon: "photo.on.rectangle.angled",
                iconColor: .systemYellow
            )
        }

        openAnnotationEditor(result, anchorScreen: screen, openedFileURL: url)
        return true
    }

    func openImageFilesWithPanel() {
        let urls = openPanelURLsProvider?() ?? runImageOpenPanel()
        guard !urls.isEmpty else { return }
        openImageFiles(urls)
    }

    private func runImageOpenPanel() -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ImageFileReader.supportedContentTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        // LSUIElement app — the panel needs explicit activation to come to the front.
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.urls : []
    }

    /// Test seam — injected by tests so no real NSAlert appears.
    var saveChoicePrompt: ((URL) -> OpenedImageSaveChoice)?

    /// Save handler for a file opened from disk (vs. a fresh capture).
    /// Returns `false` when the user cancels (window should stay open).
    @discardableResult
    func handleOpenedFileSave(
        _ rendered: CGImage,
        originalURL: URL,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date
    ) -> Bool {
        switch settings.openedImageSaveBehavior {
        case .overwrite:
            return overwriteOriginalFile(rendered, at: originalURL)
        case .copy:
            // A failed save keeps the editor open so the annotations aren't lost.
            return saveRenderedImage(rendered, sourceAppName: sourceAppName, sourceWindowTitle: sourceWindowTitle, date: date) != nil
        case .ask:
            let choice = saveChoicePrompt?(originalURL) ?? promptSaveChoice(for: originalURL)
            switch choice {
            case .overwrite:
                return overwriteOriginalFile(rendered, at: originalURL)
            case .saveAsCopy:
                return saveRenderedImage(rendered, sourceAppName: sourceAppName, sourceWindowTitle: sourceWindowTitle, date: date) != nil
            case .cancel:
                return false
            }
        }
    }

    private func promptSaveChoice(for url: URL) -> OpenedImageSaveChoice {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Save changes to \"\(url.lastPathComponent)\"?")
        alert.informativeText = String(localized: "You can overwrite the original file or save your annotations as a new file.")
        alert.addButton(withTitle: String(localized: "Save as New Copy"))
        alert.addButton(withTitle: String(localized: "Overwrite Original"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .saveAsCopy
        case .alertSecondButtonReturn:
            return .overwrite
        default:
            return .cancel
        }
    }

    @discardableResult
    private func overwriteOriginalFile(_ rendered: CGImage, at url: URL) -> Bool {
        guard let data = ImageFileWriter.data(from: rendered, matchingFormatOf: url) else {
            showToast(
                String(localized: "Couldn't overwrite file"),
                icon: "exclamationmark.triangle",
                iconColor: .systemRed
            )
            return false
        }
        do {
            try data.write(to: url, options: .atomic)
            // The history index drops the text it read from the old file (e.g. before redacting).
            NotificationCenter.default.post(name: .screenshotFileReplaced, object: url)
            return true
        } catch {
            showToast(
                String(localized: "Couldn't overwrite file"),
                icon: "exclamationmark.triangle",
                iconColor: .systemRed
            )
            return false
        }
    }

    func captureAreaAndShare() {
        logDiagnostic("Capture and Share shortcut invoked")
        // Gate: Cloud Share not configured → ask AppDelegate (via notification) to
        // open Preferences → Cloud Share tab. We avoid `NSApp.delegate as? AppDelegate`
        // because the cast fails under SwiftUI's @NSApplicationDelegateAdaptor proxying.
        guard availableShareCoordinator() != nil else {
            if settings.isCloudShareConfigured {
                // Locked Keychain or an incomplete setup: say why and open the settings to fix it.
                logDiagnostic("Cloud Share shortcut blocked: credentials unreadable")
                showCloudCredentialsUnreadable()
                NotificationCenter.default.post(name: .openScreenshotSettings, object: PreferencesTab.cloudShare)
                return
            }
            logDiagnostic("Cloud Share shortcut blocked: coordinator not configured")
            showCloudShareNotSetUp()
            return
        }

        // Upload requests are serialized by ShareCoordinator, so a capture made
        // during another upload waits in FIFO order instead of being dropped.
        startAreaCapture(action: .share)
    }

    func captureAllInOne() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        scheduleSelectionStart { [weak self] in
            self?.showFrozenAllInOneOverlay()
        }
    }

    private func startAreaCapture(action: PostCaptureAction) {
        guard !isCaptureSelectionActive else { return }
        pendingAction = action
        isSelectionFlowStarting = true
        rememberSourceApplication()
        // Always freeze the screen first, then show the selection overlay on top
        // of the frozen backdrop. Freezing captures the current frame (including
        // any open dropdowns/popovers/menus) BEFORE the overlay takes key-window
        // status and dismisses that transient UI. See showFrozenOverlay().
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay()
        }
    }

    private func scheduleSelectionStart(_ action: @escaping () -> Void) {
        pendingSelectionWorkItem?.cancel()
        let workItem = DispatchWorkItem(block: action)
        pendingSelectionWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: workItem)
    }

    func captureFullscreen() {
        pendingAction = .default
        rememberSourceApplication()
        // Capture the display the user is currently looking at (the one
        // containing the mouse cursor), not unconditionally the primary.
        // For keyboard-shortcut invocations this matches where attention is;
        // for menu-bar clicks the mouse is on the screen whose menu bar was
        // clicked. Fall back to `NSScreen.main` then the primary CGDisplay
        // so we never end up with no target at all.
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first { $0.frame.contains(mouseLocation) }
            ?? NSScreen.main
        let displayID = targetScreen?.displayID ?? CGMainDisplayID()
        settings.lastCaptureSelection = .fullscreen(screenID: displayID)

        // Freeze the display synchronously BEFORE any focus change so open
        // dropdowns/popovers/menus are baked into the capture. CGDisplayCreateImage
        // does not include the cursor, so we draw it back onto the frozen frame
        // when the user has opted into cursor-inclusive screenshots.
        let sampled = withQuickAccessHidden({ Self.syncCaptureDisplay(displayID) })
        NotificationCenter.default.post(name: .knippiCaptureDidSampleScreen, object: nil)
        if let image = sampled {
            let fullScreenRect = CGRect(origin: .zero, size: targetScreen?.frame.size ?? .zero)
            let outputImage = targetScreen.flatMap {
                cursorCompositedIfNeeded(on: image, selectionRect: fullScreenRect, screen: $0)
            } ?? image
            let result = CaptureResult(
                image: outputImage,
                mode: .fullscreen,
                captureRect: CGDisplayBounds(displayID),
                displayID: displayID
            )
            handleCaptureResult(result)
            return
        }

        Task {
            do {
                let result = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureFullscreen(
                        displayID: displayID,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                }
                handleCaptureResult(result)
            } catch {
                handleCaptureFailure(error, context: "Fullscreen capture")
            }
        }
    }

    func captureScrolling() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        // Freeze first (preserves open dropdowns), then select area on the
        // frozen backdrop. After selection, dismiss the freeze layer and run
        // the live scrolling capture on the real desktop.
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { rect, screen in
                self?.startScrollingCapture(rect: rect, screen: screen)
            }
        }
    }

    /// Self-timer area capture: pick area, show countdown HUD, then capture.
    /// Uses `settings.selfTimerDurationSeconds` as the delay.
    func captureAreaWithSelfTimer() {
        guard !isCaptureSelectionActive else { return }
        isSelectionFlowStarting = true
        pendingAction = .default
        rememberSourceApplication()
        let seconds = settings.selfTimerDurationSeconds
        // Freeze first (preserves open dropdowns), then select area on the
        // frozen backdrop. After selection, dismiss the freeze layer and run
        // the self-timer countdown + live capture.
        scheduleSelectionStart { [weak self] in
            self?.showFrozenOverlay { rect, screen in
                self?.runSelfTimerThenCapture(rect: rect, screen: screen, seconds: seconds)
            }
        }
    }

    func captureWindow() {
        pendingAction = .default
        isSelectionFlowStarting = true
        pendingSourceApplication = nil
        // Enumerate windows first (async, no focus change), then freeze the
        // screen and show the window-selection overlay on the frozen backdrop.
        // Freezing happens AFTER enumeration but BEFORE the overlay takes key
        // status, so any open dropdown/popover is baked into the frozen frame
        // and won't disappear when our overlay becomes key.
        Task {
            do {
                // Exclude capture chrome (not all Knippi windows like Settings)
                // so Quick Access cards cannot be selected as screenshot content.
                let overlayIDs = Set(overlayWindows.map { CGWindowID($0.windowNumber) })
                let quickAccessIDs = Set(quickAccessWindows.map { CGWindowID($0.windowNumber) })
                let windows = try await ContentEnumerator.windows()
                    .filter { !overlayIDs.contains($0.id) && !quickAccessIDs.contains($0.id) }

                guard !windows.isEmpty else {
                    isSelectionFlowStarting = false
                    Self.captureLogger.notice("No windows found to capture")
                    return
                }

                showFrozenOverlay(mode: .windowSelection(windows))
            } catch {
                isSelectionFlowStarting = false
                handleCaptureFailure(error, context: "Window enumeration")
            }
        }
    }

    /// Set by automation commands that capture with no on-screen step. A capture
    /// that completes before it expires posts a notification; a failed or
    /// skipped capture just lets it lapse.
    private var automatedCaptureDeadline: Date?
    private var lastAutomatedCaptureAt: Date?
    /// Minimum gap between two silent captures another app triggers (audit P2b).
    static let automatedCaptureMinimumInterval: TimeInterval = 2

    /// Returns false (and marks nothing) when another automated capture ran less than
    /// `automatedCaptureMinimumInterval` ago, so a looping caller can't fire captures back to back.
    @discardableResult
    func markNextCaptureAsAutomated(now: Date = Date()) -> Bool {
        if let last = lastAutomatedCaptureAt,
           now.timeIntervalSince(last) < Self.automatedCaptureMinimumInterval {
            return false
        }
        lastAutomatedCaptureAt = now
        automatedCaptureDeadline = now.addingTimeInterval(10)
        return true
    }

    /// Replay the last area or fullscreen capture without showing the
    /// selection overlay. Bound to the user-assignable "Capture Previous
    /// Area" global shortcut. Silent no-op when nothing has been captured
    /// yet, or when the saved display is no longer connected.
    ///
    /// `pendingAction` is reset to `.default` on every branch so a previous
    /// `Capture Area & Annotate` (or any other mode-specific entry point)
    /// that left `pendingAction` non-default can't leak into the replay.
    /// The no-op paths clear `automatedCaptureDeadline`: an automation request
    /// that captures nothing must not flag the user's next own capture as
    /// "taken by another app" (audit C15, 21.11.).
    func replayLastCapture() {
        guard let selection = settings.lastCaptureSelection else {
            automatedCaptureDeadline = nil
            return
        }
        switch selection {
        case let .area(x, y, width, height, screenID):
            guard let screen = NSScreen.screens.first(where: { $0.displayID == screenID }) else {
                automatedCaptureDeadline = nil
                return
            }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            pendingAction = .default
            performAreaCapture(rect: rect, screen: screen)
        case let .fullscreen(screenID):
            pendingAction = .default
            Task {
                do {
                    let result = try await self.withQuickAccessHidden {
                        try await ScreenCaptureManager.captureFullscreen(
                            displayID: screenID,
                            showsCursor: self.settings.screenshotShowsCursor
                        )
                    }
                    handleCaptureResult(result)
                } catch {
                    handleCaptureFailure(error, context: "Fullscreen replay")
                }
            }
        }
    }

    private func showOverlay(
        mode: CaptureOverlayMode = .area,
        isScrollingCapture: Bool = false,
        selfTimerSeconds: Int? = nil,
        isAllInOne: Bool = false,
        areaSelected: ((CGRect, NSScreen) -> Void)? = nil
    ) {
        dismissOverlay()
        dismissAllInOneToolbar()
        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                self?.dismissOverlay()
                if let areaSelected {
                    self?.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                    areaSelected(rect, screen)
                } else if isAllInOne {
                    self?.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                    self?.showAllInOneToolbar(selectionRect: rect, screen: screen)
                } else if isScrollingCapture {
                    self?.startScrollingCapture(rect: rect, screen: screen)
                } else if let seconds = selfTimerSeconds {
                    self?.runSelfTimerThenCapture(rect: rect, screen: screen, seconds: seconds)
                } else {
                    self?.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                    self?.performAreaCapture(rect: rect, screen: screen)
                }
            }
            overlay.onWindowSelected = { [weak self] windowID in
                self?.dismissOverlay()
                // Window captures are intentionally not persisted for replay;
                // see `StoredCaptureSelection` docs for the rationale.
                self?.performWindowCapture(windowID: windowID)
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self] in
                self?.handleSelectionCancelled()
            }
            overlay.activate(mode: mode)
            overlayWindows.append(overlay)
        }
    }

    private func showFrozenAllInOneOverlay() {
        dismissOverlay()

        let frozenScreens = captureFrozenScreens()
        guard !frozenScreens.isEmpty else {
            showOverlay(mode: .area, isAllInOne: true)
            return
        }

        showFreezeWindows(frozenScreens)
        let frozenImagesByDisplayID = Dictionary(
            uniqueKeysWithValues: frozenScreens.map { ($0.0.displayID, $0.1) }
        )

        for (screen, frozenImage) in frozenScreens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty
            )
            overlay.setFrozenBackground(frozenImage)
            overlay.onAreaSelected = { [weak self] rect, screen in
                guard let self else { return }
                self.dismissSelectionOverlays()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                self.showAllInOneToolbar(
                    selectionRect: rect,
                    screen: screen,
                    frozenImage: frozenImagesByDisplayID[screen.displayID]
                )
            }
            overlay.onWindowSelected = { [weak self] windowID in
                self?.dismissOverlay()
                self?.performWindowCapture(windowID: windowID)
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self] in
                self?.handleSelectionCancelled()
            }
            overlay.activate(mode: .area)
            overlayWindows.append(overlay)
        }
    }

    private func showAllInOneToolbar(
        selectionRect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage? = nil
    ) {
        dismissAllInOneToolbar()

        let visiblePresets = settings.capturePresetsEnabled ? settings.visiblePresets : [.freeform]
        let activePreset = settings.capturePresetsEnabled ? settings.capturePreset : .freeform
        let toolbar = CaptureAllInOneToolbarWindow(
            selectionRect: selectionRect,
            screen: screen,
            presets: visiblePresets,
            activePreset: activePreset,
            frozenImage: frozenImage
        )
        toolbar.onPresetChanged = { [weak self] preset in
            guard let self, self.settings.capturePresetsEnabled else { return }
            self.settings.capturePreset = preset
        }
        toolbar.onArea = { [weak self] _ in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.captureAllInOne()
        }
        toolbar.onFullscreen = { [weak self] in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.captureFullscreen()
        }
        toolbar.onWindow = { [weak self] in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.captureWindow()
        }
        toolbar.onColor = { [weak self] in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.pendingSourceApplication = nil
            self.pickColor()
        }
        toolbar.onScrolling = { [weak self] rect in
            guard let self, FeatureFlags.scrollingCapture else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.startScrollingCapture(rect: rect, screen: screen)
        }
        toolbar.onTimer = { [weak self] rect in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.runSelfTimerThenCapture(
                rect: rect,
                screen: screen,
                seconds: self.settings.selfTimerDurationSeconds
            )
        }
        toolbar.onOCR = { [weak self] rect in
            guard let self else { return }
            if self.handleFrozenAllInOneAction(
                rect: rect,
                screen: screen,
                frozenImage: frozenImage,
                action: .ocr
            ) {
                return
            }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.pendingAction = .ocr
            self.performAreaCapture(rect: rect, screen: screen)
        }
        toolbar.onAnnotationRenderFailed = { [weak self] in
            // (audit C12, 21.11.)
            self?.showToast(
                String(localized: "Couldn't apply the annotations. Nothing was exported."),
                icon: "exclamationmark.triangle",
                iconColor: .systemYellow
            )
        }
        toolbar.onOCRRendered = { [weak self] image, _ in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.ocrCoordinator?.startVisualOCR(image: image, anchorScreen: screen)
        }
        toolbar.onRecording = { [weak self] rect in
            guard let self, FeatureFlags.screenRecording else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.recordingCoordinator?.startRecordingFlow(withSelectedArea: rect, screen: screen)
        }
        toolbar.onAnnotate = { [weak self] rect in
            guard let self else { return }
            if self.handleFrozenAllInOneAction(
                rect: rect,
                screen: screen,
                frozenImage: frozenImage,
                action: .inlineAnnotate
            ) {
                return
            }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.pendingAction = .inlineAnnotate
            self.performAreaCapture(rect: rect, screen: screen)
        }
        toolbar.onCopy = { [weak self] rect in
            guard let self else { return }
            if self.handleFrozenAllInOneAction(
                rect: rect,
                screen: screen,
                frozenImage: frozenImage,
                action: .clipboard
            ) {
                return
            }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.pendingAction = .clipboard
            self.performAreaCapture(rect: rect, screen: screen)
        }
        toolbar.onCopyRendered = { [weak self] image, _ in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.copyRenderedImage(image)
        }
        toolbar.onSave = { [weak self] rect in
            guard let self else { return }
            if self.handleFrozenAllInOneAction(
                rect: rect,
                screen: screen,
                frozenImage: frozenImage,
                action: .save
            ) {
                return
            }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.pendingAction = .save
            self.performAreaCapture(rect: rect, screen: screen)
        }
        toolbar.onSaveRendered = { [weak self] image, _ in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.saveRenderedImage(image, sourceAppName: self.pendingSourceApplication?.name)
            self.pendingSourceApplication = nil
        }
        toolbar.onPin = { [weak self] rect in
            guard let self else { return }
            if self.handleFrozenAllInOneAction(
                rect: rect,
                screen: screen,
                frozenImage: frozenImage,
                action: .pin
            ) {
                return
            }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
            self.pendingAction = .pin
            self.performAreaCapture(rect: rect, screen: screen)
        }
        toolbar.onPinRendered = { [weak self] image, rect in
            guard let self else { return }
            self.dismissAllInOneToolbar()
            self.dismissFreezeWindows()
            self.pinRenderedImage(
                image,
                anchor: self.globalRect(fromScreenLocalRect: rect, screen: screen),
                sourceAppName: self.pendingSourceApplication?.name
            )
            self.pendingSourceApplication = nil
        }
        toolbar.onCancel = { [weak self] in
            self?.pendingSourceApplication = nil
            self?.dismissAllInOneToolbar()
            self?.dismissFreezeWindows()
        }

        allInOneToolbarWindow = toolbar
        toolbar.show()
    }

    /// Show the Self-Timer HUD on the screen the user just selected an area
    /// on, then fire the capture once the countdown finishes. Esc / click on
    /// the HUD cancels the capture entirely (no fallback capture).
    private func runSelfTimerThenCapture(rect: CGRect, screen: NSScreen, seconds: Int) {
        // Tear down any stale HUD first (defensive — there shouldn't be one).
        selfTimerHUD?.dismiss()

        let hud = SelfTimerHUD()
        selfTimerHUD = hud
        hud.show(
            on: screen,
            selectionRect: rect,
            duration: seconds,
            playTickSound: settings.selfTimerPlayTickSound,
            savedPosition: settings.selfTimerHUDPosition,
            persistPosition: { [weak self] origin in
                self?.settings.selfTimerHUDPosition = origin
            },
            onComplete: { [weak self] in
                self?.selfTimerHUD = nil
                self?.performAreaCapture(rect: rect, screen: screen)
            },
            onCancel: { [weak self] in
                self?.selfTimerHUD = nil
                // Reset pendingAction; the user explicitly bailed.
                self?.pendingAction = .default
            }
        )
    }

    /// Two-window freeze architecture for preserving popups/dropdowns:
    ///
    /// 1. Bottom window: OPAQUE, shows frozen image, completely replaces the
    ///    live desktop. isOpaque=true means no compositing with what's behind
    ///    → no sub-pixel mismatch → no shaking. Pre-rendered before showing.
    ///
    /// 2. Top window: TRANSPARENT overlay for crosshair + selection + dark tint.
    ///
    /// `areaSelected` is invoked when the user confirms an area selection for
    /// flows that should use the live desktop after selection, such as
    /// scrolling capture or the self-timer.
    private func showFrozenOverlay(
        mode: CaptureOverlayMode = .area,
        areaSelected: ((CGRect, NSScreen) -> Void)? = nil
    ) {
        // Starting a replacement overlay is not the end of capture. In
        // particular, posting `knippiCaptureDidEnd` here would briefly resume a
        // parked discard alert before the next freeze parks it again.
        dismissOverlay(notifyingCaptureEnd: false)

        let frozenScreens = captureFrozenScreens()
        // Freeze first so an open system alert remains visible in the image
        // being selected. Only then end its modal event loop, which releases
        // pointer events for the overlay without removing the alert from the
        // already-frozen desktop.
        NotificationCenter.default.post(name: .knippiCaptureDidFreezeDesktop, object: nil)
        guard !frozenScreens.isEmpty else {
            // Without Screen Recording permission the selection could only end
            // in an error, so the notice comes before the overlay, as for the
            // colour picker.
            if !CGPreflightScreenCaptureAccess() {
                handleSelectionCancelled()
                CapturePermissionNotice.show()
                return
            }
            showOverlay(mode: mode, areaSelected: areaSelected)
            return
        }

        let selectableWindowsByID: [CGWindowID: WindowInfo]
        if case let .windowSelection(windows) = mode {
            selectableWindowsByID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        } else {
            selectableWindowsByID = [:]
        }

        showFreezeWindows(frozenScreens)

        // Step 2: Create transparent overlay windows (top layer) for selection
        for (screen, frozenImage) in frozenScreens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                guard let self else { return }
                self.dismissOverlay()
                self.settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
                if let areaSelected {
                    areaSelected(rect, screen)
                } else if let result = self.frozenAreaResult(rect: rect, screen: screen, frozenImage: frozenImage) {
                    self.handleCaptureResult(result)
                }
            }
            overlay.onWindowSelected = { [weak self] windowID in
                guard let self else { return }
                self.dismissOverlay()
                if let window = selectableWindowsByID[windowID],
                   Self.shouldUseFrozenWindowCapture(windowLayer: window.windowLayer),
                   let result = self.frozenWindowResult(
                       window: window,
                       screen: screen,
                       frozenImage: frozenImage
                   ) {
                    self.handleCaptureResult(result)
                } else {
                    self.performWindowCapture(windowID: windowID)
                }
            }
            overlay.onWindowsSelected = { [weak self] windowIDs in
                self?.dismissOverlay()
                self?.performMultiWindowCapture(windowIDs: windowIDs)
            }
            overlay.onCancelled = { [weak self] in
                self?.handleSelectionCancelled()
            }
            overlay.setFrozenBackground(frozenImage)
            overlay.activate(mode: mode)
            overlayWindows.append(overlay)
        }
    }

    nonisolated static func shouldUseFrozenWindowCapture(windowLayer: Int) -> Bool {
        windowLayer != 0
    }

    nonisolated static func frozenWindowCaptureRect(
        windowRect: CGRect,
        screenSize: CGSize,
        windowLayer: Int,
        appName: String,
        appBundleIdentifier: String?,
        captureWindowShadow: Bool
    ) -> CGRect {
        let hasIdentifiedApplication = !appName.isEmpty
            || !(appBundleIdentifier?.isEmpty ?? true)
        let includesNativeShadow = captureWindowShadow
            && hasIdentifiedApplication
            && windowLayer > 0
            && windowLayer < Int(CGWindowLevelForKey(.screenSaverWindow))
            && windowLayer != Int(CGWindowLevelForKey(.mainMenuWindow))
        guard includesNativeShadow else { return windowRect }

        let shorterSide = min(windowRect.width, windowRect.height)
        let padding = max(30, shorterSide * 0.04) + 20
        let screenBounds = CGRect(origin: .zero, size: screenSize)
        let paddedRect = windowRect
            .insetBy(dx: -padding, dy: -padding)
            .intersection(screenBounds)
        return paddedRect.isNull || paddedRect.isEmpty ? windowRect : paddedRect
    }

    private func captureFrozenScreens() -> [(NSScreen, CGImage)] {
        defer { NotificationCenter.default.post(name: .knippiCaptureDidSampleScreen, object: nil) }
        return withQuickAccessHidden {
            NSScreen.screens.compactMap { screen in
                guard let image = Self.syncCaptureDisplay(screen.displayID) else { return nil }
                return (screen, image)
            }
        }
    }

    /// Quick Access previews show the preceding capture and must be absent
    /// from any new screenshot. Hide only visible cards for the sampling
    /// interval, then restore them immediately.
    func withQuickAccessHidden<T>(_ operation: () throws -> T) rethrows -> T {
        let visibleWindows = quickAccessWindows.filter(\.isVisible)
        guard !visibleWindows.isEmpty else {
            return try operation()
        }
        hideQuickAccessWindowsImmediately(visibleWindows)
        CATransaction.flush()
        // The synchronous display API can otherwise return a stale compositor
        // frame from before orderOut reached WindowServer.
        Thread.sleep(forTimeInterval: 1.0 / 60.0)
        defer { visibleWindows.forEach { $0.orderFrontRegardless() } }
        return try operation()
    }

    func withQuickAccessHidden<T>(_ operation: @MainActor () async throws -> T) async rethrows -> T {
        let visibleWindows = quickAccessWindows.filter(\.isVisible)
        guard !visibleWindows.isEmpty else {
            return try await operation()
        }
        hideQuickAccessWindowsImmediately(visibleWindows)
        CATransaction.flush()
        try? await Task.sleep(for: .milliseconds(20))
        defer {
            visibleWindows
                .filter { window in quickAccessWindows.contains { $0 === window } }
                .forEach { $0.orderFrontRegardless() }
        }
        return try await operation()
    }

    /// `QuickAccessWindow` normally uses the utility-window transition. That
    /// leaves its fade-out pixels on screen long enough to leak into a capture,
    /// so suppress the animation only while ordering it out for sampling.
    private func hideQuickAccessWindowsImmediately(_ windows: [QuickAccessWindow]) {
        windows.forEach { window in
            let animationBehavior = window.animationBehavior
            window.animationBehavior = .none
            window.orderOut(nil)
            window.animationBehavior = animationBehavior
        }
    }

    private func showFreezeWindows(_ frozenScreens: [(NSScreen, CGImage)]) {
        for (screen, frozenImage) in frozenScreens {
            let freezeWin = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            freezeWin.level = .screenSaver - 1
            freezeWin.isOpaque = true
            freezeWin.hasShadow = false
            freezeWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            freezeWin.hidesOnDeactivate = false

            let imageView = NSImageView(frame: NSRect(origin: .zero, size: screen.frame.size))
            imageView.image = NSImage(cgImage: frozenImage, size: screen.frame.size)
            imageView.imageScaling = .scaleAxesIndependently
            freezeWin.contentView = imageView
            freezeWin.orderFrontRegardless()
            freezeWindows.append(freezeWin)
        }
    }

    private func performWindowCapture(windowID: CGWindowID) {
        Task {
            do {
                // Shadow off: the plain window. Shadow on: either the native
                // macOS shadow on transparency, or our own uniform padding +
                // frosted glass backdrop.
                let treatment = Self.windowCaptureTreatment(
                    captureWindowShadow: self.settings.captureWindowShadow,
                    background: self.settings.windowCaptureBackground
                )
                let (result, desktopBg) = try await self.withQuickAccessHidden {
                    let result = try await ScreenCaptureManager.captureWindow(
                        windowID: windowID,
                        includeShadow: treatment == .nativeShadow,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                    var desktopBg: CGImage?
                    if treatment == .frostedGlass {
                        // Capture the real desktop behind the window (excluding the
                        // window itself) for the frosted glass background.
                        // Padding = 4% of the shorter side, plus room for shadow blur.
                        // In points, like the crop it is applied to: a Retina window
                        // image has twice as many pixels as points.
                        let pixelsPerPoint = NSScreen.screens
                            .first(where: { $0.displayID == result.displayID })?
                            .backingScaleFactor ?? 1
                        let shorter = min(CGFloat(result.image.width), CGFloat(result.image.height)) / pixelsPerPoint
                        let padding = max(30, shorter * 0.04) + 20
                        desktopBg = try await ScreenCaptureManager.captureDesktopBehindWindow(
                            windowID: windowID,
                            padding: padding
                        )
                    }
                    return (result, desktopBg)
                }
                if let desktopBg,
                   let composited = Self.compositeWindowWithFrostedGlass(
                       windowImage: result.image,
                       desktopBackground: desktopBg
                   ) {
                    let enhanced = CaptureResult(
                        image: composited,
                        mode: result.mode,
                        captureRect: result.captureRect,
                        windowName: result.windowName,
                        appName: result.appName,
                        appBundleIdentifier: result.appBundleIdentifier,
                        timestamp: result.timestamp,
                        displayID: result.displayID
                    )
                    handleCaptureResult(enhanced)
                    return
                }
                handleCaptureResult(result)
            } catch {
                handleCaptureFailure(error, context: "Window capture")
            }
        }
    }

    enum WindowCaptureTreatment: Equatable {
        /// Window only, no shadow, no backdrop.
        case plain
        /// ScreenCaptureKit's native shadow on a transparent background.
        case nativeShadow
        /// Own shadow over a blurred copy of the desktop.
        case frostedGlass
    }

    nonisolated static func windowCaptureTreatment(
        captureWindowShadow: Bool,
        background: WindowCaptureBackground
    ) -> WindowCaptureTreatment {
        guard captureWindowShadow else { return .plain }
        switch background {
        case .transparentShadow: return .nativeShadow
        case .frostedGlass: return .frostedGlass
        }
    }

    /// Capture multiple windows and composite them at their screen positions.
    /// Skips the single-window frosted-glass treatment — it doesn't apply to a scene.
    private func performMultiWindowCapture(windowIDs: [CGWindowID]) {
        Task {
            do {
                let result = try await ScreenCaptureManager.captureWindows(
                    windowIDs: windowIDs,
                    showsCursor: settings.screenshotShowsCursor
                )
                handleCaptureResult(result)
            } catch {
                handleCaptureFailure(error, context: "Multi-window capture")
            }
        }
    }

    /// Composite a window screenshot over a frosted-glass version of the real
    /// desktop background, with uniform padding, rounded corners, and a soft
    /// drop shadow.
    private static func compositeWindowWithFrostedGlass(
        windowImage: CGImage,
        desktopBackground: CGImage
    ) -> CGImage? {
        let outW = desktopBackground.width
        let outH = desktopBackground.height
        guard outW > 0, outH > 0 else { return nil }

        let imgW = CGFloat(windowImage.width)
        let imgH = CGFloat(windowImage.height)
        let canvasSize = CGSize(width: outW, height: outH)
        let shadowRadius: CGFloat = 20
        let cornerRadius: CGFloat = 12

        // Centre the window in the canvas
        let offsetX = (CGFloat(outW) - imgW) / 2
        let offsetY = (CGFloat(outH) - imgH) / 2
        let imageRect = CGRect(x: offsetX, y: offsetY, width: imgW, height: imgH)
        let roundedPath = CGPath(roundedRect: imageRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        // --- Blur the desktop background via CoreImage ---
        guard let backdrop = frostedGlassBackdrop(from: desktopBackground, targetSize: canvasSize) else { return nil }

        // --- Composite ---
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let canvasRect = CGRect(x: 0, y: 0, width: outW, height: outH)

        // 1. Draw frosted desktop backdrop
        ctx.draw(backdrop, in: canvasRect)

        // 2. Draw soft shadow — clip to OUTSIDE the rounded rect so the
        //    white fill used to generate the shadow never bleeds into the
        //    corner area (which would show as white corner artifacts).
        ctx.saveGState()
        let outerPath = CGMutablePath()
        outerPath.addRect(canvasRect)
        outerPath.addPath(roundedPath)
        ctx.addPath(outerPath)
        ctx.clip(using: .evenOdd)
        ctx.setShadow(
            offset: CGSize(width: 0, height: -4),
            blur: shadowRadius,
            color: NSColor.black.withAlphaComponent(0.25).cgColor
        )
        ctx.addPath(roundedPath)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        // 3. Draw window clipped to rounded corners
        ctx.saveGState()
        ctx.addPath(roundedPath)
        ctx.clip()
        ctx.draw(windowImage, in: imageRect)
        ctx.restoreGState()

        return ctx.makeImage()
    }

    /// Blur and slightly saturate a desktop background image for the frosted
    /// glass effect behind window captures.
    private static func frostedGlassBackdrop(from image: CGImage, targetSize: CGSize) -> CGImage? {
        let srcW = CGFloat(image.width)
        let srcH = CGFloat(image.height)
        guard srcW > 0, srcH > 0 else { return nil }

        var ci = CIImage(cgImage: image)

        // Aspect-fill to target size with slight overshoot to avoid blur edges.
        let coverScale = max(targetSize.width / srcW, targetSize.height / srcH) * 1.05
        ci = ci.transformed(by: CGAffineTransform(scaleX: coverScale, y: coverScale))
        let tx = (targetSize.width - ci.extent.width) / 2 - ci.extent.minX
        let ty = (targetSize.height - ci.extent.height) / 2 - ci.extent.minY
        ci = ci.transformed(by: CGAffineTransform(translationX: tx, y: ty))

        // Boost saturation slightly for richer colours.
        if let f = CIFilter(name: "CIColorControls", parameters: [
            kCIInputImageKey: ci,
            kCIInputSaturationKey: 1.4,
            kCIInputBrightnessKey: 0.0,
            kCIInputContrastKey: 0.98,
        ]), let out = f.outputImage {
            ci = out
        }

        // Heavy Gaussian blur for frosted glass look.
        let clamped = ci.clampedToExtent()
        if let f = CIFilter(name: "CIGaussianBlur", parameters: [
            kCIInputImageKey: clamped,
            kCIInputRadiusKey: 80.0,
        ]), let out = f.outputImage {
            ci = out
        }

        let ciCtx = CIContext(options: nil)
        return ciCtx.createCGImage(ci, from: CGRect(origin: .zero, size: targetSize))
    }

    /// Esc or right-click in a selection overlay. Drops the chosen post-capture action too:
    /// otherwise the next full-screen, window or scrolling capture would still be
    /// shared, pinned or copied (audit C1, 21.11.).
    func handleSelectionCancelled() {
        pendingSourceApplication = nil
        pendingAction = .default
        dismissOverlay()
    }

    private func dismissOverlay(notifyingCaptureEnd: Bool = true) {
        pendingSelectionWorkItem?.cancel()
        pendingSelectionWorkItem = nil
        isSelectionFlowStarting = false
        dismissSelectionOverlays()
        dismissFreezeWindows()
        if notifyingCaptureEnd {
            NotificationCenter.default.post(name: .knippiCaptureDidEnd, object: nil)
        }
    }

    private func dismissSelectionOverlays() {
        for window in overlayWindows {
            window.deactivate()
        }
        overlayWindows.removeAll()
    }

    private func dismissFreezeWindows() {
        // Fading a display-sized window blends through black instead of the
        // windows behind it; the frozen frame matches the live screen, so cut.
        freezeWindows.forEach { $0.orderOut(nil) }
        freezeWindows.removeAll()
    }

    private func dismissAllInOneToolbar() {
        allInOneToolbarWindow?.close()
        allInOneToolbarWindow = nil
    }

    // MARK: - Scrolling Capture

    /// Saved capture rect (ScreenCaptureKit coordinates) for deferred start.
    private var scrollCaptureRect: CGRect = .zero
    private var scrollCaptureDisplayID: CGDirectDisplayID = 0

    private func startScrollingCapture(rect: CGRect, screen: NSScreen) {
        // One scrolling capture at a time; a second overlay would orphan the first.
        guard scrollCaptureOverlay == nil else { return }
        let screenFrame = screen.frame
        let clampedSelection = ScrollCaptureGeometry.clampedScreenLocalSelection(
            selectionRect: rect,
            screenFrame: screenFrame,
            visibleFrame: screen.visibleFrame
        )
        guard !clampedSelection.isNull,
              clampedSelection.width >= 2,
              clampedSelection.height >= 2 else {
            pendingAction = .default
            showToast(
                String(localized: "Area too small"),
                icon: "exclamationmark.triangle",
                iconColor: .systemYellow,
                screen: screen
            )
            return
        }

        scrollCaptureRect = ScrollCaptureGeometry.topLeftCaptureRect(
            screenLocalSelection: clampedSelection,
            screenHeight: screenFrame.height
        )
        scrollCaptureDisplayID = screen.displayID

        // Show persistent overlay: selection border + controls + preview
        let overlay = ScrollCaptureOverlay()
        self.scrollCaptureOverlay = overlay

        overlay.onStart = { [weak self] in
            self?.beginScrollingCaptureLoop()
        }

        overlay.onAutoStart = { [weak self] in
            self?.beginScrollingCaptureLoop(autoScroll: true)
        }

        overlay.onDone = { [weak self] in
            self?.finishScrollingCapture()
        }

        overlay.onCancel = { [weak self] in
            self?.cancelScrollingCapture()
        }

        overlay.show(selectionRect: clampedSelection, screen: screen)
    }

    /// Called when user clicks Start — begins the capture loop.
    private func beginScrollingCaptureLoop(autoScroll: Bool = false) {
        // Start can arrive twice (Return and a click); keep the running loop.
        guard scrollCaptureController == nil, scrollCaptureOverlay != nil else { return }
        let captureRect = scrollCaptureRect
        let displayID = scrollCaptureDisplayID
        if autoScroll, !ScrollCaptureAutoScroller.isPermitted {
            ScrollCaptureAutoScroller.requestPermission()
            showToast(
                ScrollCaptureAutoScroller.usesSplitPermissionName
                    ? String(localized: "Auto scroll needs System & App Protection Override in System Settings")
                    : String(localized: "Auto scroll needs Accessibility permission in System Settings"),
                icon: "hand.raised",
                iconColor: .systemYellow
            )
            return
        }

        // Diagnostics for the test copy only (`scripts/sichttest.sh`):
        // `defaults write dev.mwlr.knippi.sichttest debugScrollFramesFolder <path>`.
        // Never in the shipped app: any process of the user could set the
        // default and collect every scrolling capture without its own
        // Screen Recording permission.
        let isTestCopy = Bundle.main.bundleIdentifier == "dev.mwlr.knippi.sichttest"
        let debugFolder = (isTestCopy ? UserDefaults.standard.string(forKey: "debugScrollFramesFolder") : nil).map {
            URL(fileURLWithPath: $0).appendingPathComponent(
                "scroll-\(Int(Date().timeIntervalSince1970))", isDirectory: true
            )
        }
        let config = ScrollCaptureConfig(
            captureRect: captureRect,
            displayID: displayID,
            debugFrameDirectory: debugFolder
        )
        let controller = ScrollCaptureController(
            config: config,
            autoScroller: autoScroll
                ? ScrollCaptureAutoScroller.make(captureRect: captureRect, displayID: displayID)
                : nil
        )
        self.scrollCaptureController = controller

        scrollCaptureOverlay?.setCapturing(true)
        let startedAt = ContinuousClock.now

        // Callbacks of a run that was cancelled (or replaced by a newer one)
        // must not touch the current overlay.
        controller.start(
            onProgress: { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.scrollCaptureController === controller,
                          let preview = progress.preview else { return }
                    self.scrollCaptureOverlay?.updatePreview(
                        image: preview,
                        height: progress.currentHeight,
                        frameCount: progress.frameCount,
                        isTrackingLost: progress.isTrackingLost
                    )
                }
            },
            onComplete: { [weak self] outcome in
                Task { @MainActor in
                    guard let self, self.scrollCaptureController === controller else { return }
                    self.scrollCaptureOverlay?.close()
                    self.scrollCaptureOverlay = nil
                    self.scrollCaptureController = nil

                    let image: CGImage?
                    defer {
                        Self.captureLogger.info("Scrolling capture ended: \(String(describing: outcome).prefix(9), privacy: .public), \(image?.width ?? 0, privacy: .public)×\(image?.height ?? 0, privacy: .public) px after \(startedAt.duration(to: .now).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1))), privacy: .public)")
                    }
                    switch outcome {
                    case let .finished(finished):
                        image = finished
                    case .cancelled:
                        image = nil
                    case let .failed(error, partial):
                        image = partial
                        self.handleScrollingCaptureFailure(error, keptPartialImage: partial != nil)
                    }
                    guard let image else { return }
                    self.handleCaptureResult(CaptureResult(
                        image: image,
                        mode: .scrolling,
                        captureRect: captureRect,
                        displayID: displayID
                    ))
                    // The page went on, but the image stopped at its limit.
                    if image.height >= config.maxHeight {
                        self.showToast(
                            String(localized: "Maximum length reached – the rest of the page is missing"),
                            icon: "exclamationmark.triangle",
                            iconColor: .systemYellow
                        )
                    }
                }
            }
        )
    }

    /// The screen stopped answering mid-capture (e.g. permission revoked).
    private func handleScrollingCaptureFailure(_ error: Error, keptPartialImage: Bool) {
        if case .permissionMissing = CaptureErrorPresentation.forError(error) {
            Self.captureLogger.error("Scrolling capture stopped: permission missing")
            CapturePermissionNotice.show()
            return
        }
        Self.captureLogger.error("Scrolling capture stopped: \(error.localizedDescription, privacy: .public)")
        showToast(
            keptPartialImage
                ? String(localized: "Scrolling capture stopped early")
                : String(localized: "Screenshot failed"),
            icon: "exclamationmark.triangle",
            iconColor: .systemYellow
        )
    }

    private func finishScrollingCapture() {
        scrollCaptureController?.stop()
    }

    private func cancelScrollingCapture() {
        scrollCaptureController?.cancel()
        scrollCaptureOverlay?.close()
        scrollCaptureOverlay = nil
        scrollCaptureController = nil
    }

    private func performAreaCapture(rect: CGRect, screen: NSScreen) {
        Task {
            do {
                let screenFrame = screen.frame
                // rect is already in view-local coords (0..screenWidth, 0..screenHeight, bottom-left origin)
                // Only flip Y for ScreenCaptureKit (top-left origin)
                let screenRect = CGRect(
                    x: rect.origin.x,
                    y: screenFrame.height - rect.origin.y - rect.height,
                    width: rect.width,
                    height: rect.height
                )
                let displayID = screen.displayID
                let result = try await self.withQuickAccessHidden {
                    try await ScreenCaptureManager.captureArea(
                        rect: screenRect,
                        displayID: displayID,
                        showsCursor: self.settings.screenshotShowsCursor
                    )
                }
                handleCaptureResult(result)
            } catch {
                handleCaptureFailure(error, context: "Area capture")
            }
        }
    }

    private func quickAccessAnimationSourceFrame(for result: CaptureResult) -> NSRect? {
        guard let screen = screenFor(result: result) else { return nil }

        switch result.mode {
        case .area, .scrolling:
            // Area and scrolling captures store a display-local, top-left
            // capture rect. Convert it back to AppKit's global bottom-left
            // coordinate space for the window animation.
            let localRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: result.captureRect,
                screenHeight: screen.frame.height
            )
            guard localRect.width > 0, localRect.height > 0 else { return nil }
            return globalRect(fromScreenLocalRect: localRect, screen: screen)

        case .fullscreen:
            // Fullscreen results carry a global display frame. The AppKit
            // screen frame is already the exact animation source rectangle.
            return screen.frame

        case .window:
            // Window and multi-window results carry global ScreenCaptureKit
            // coordinates. First make them local to the originating display;
            // treating them as local (as area captures are) double-applies
            // the display origin on secondary monitors.
            let displayBounds = CGDisplayBounds(screen.displayID)
            let localTopLeftRect = CaptureDisplayGeometry.displayLocalRect(
                fromGlobalTopLeftRect: result.captureRect,
                displayBounds: displayBounds
            )
            guard !localTopLeftRect.isNull, !localTopLeftRect.isEmpty else { return nil }
            let localRect = CaptureDisplayGeometry.screenLocalRect(
                fromTopLeftCaptureRect: localTopLeftRect,
                screenHeight: displayBounds.height
            )
            return globalRect(fromScreenLocalRect: localRect, screen: screen)
        }
    }

    private func handleFrozenAllInOneAction(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage?,
        action: PostCaptureAction
    ) -> Bool {
        guard let frozenImage,
              let result = frozenAreaResult(rect: rect, screen: screen, frozenImage: frozenImage) else {
            return false
        }

        dismissAllInOneToolbar()
        settings.lastCaptureSelection = .area(rect: rect, screenID: screen.displayID)
        pendingAction = action
        handleCaptureResult(result)
        dismissFreezeWindows()
        return true
    }

    private func frozenAreaResult(
        rect: CGRect,
        screen: NSScreen,
        frozenImage: CGImage
    ) -> CaptureResult? {
        let cropRect = CaptureDisplayGeometry.frozenImageCropRect(
            screenLocalRect: rect,
            screenSize: screen.frame.size,
            imageSize: CGSize(width: frozenImage.width, height: frozenImage.height)
        )
        guard !cropRect.isEmpty,
              let cropped = frozenImage.cropping(to: cropRect) else {
            return nil
        }

        let captureRect = CGRect(
            x: rect.origin.x,
            y: screen.frame.height - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
        let image = cursorCompositedIfNeeded(
            on: cropped,
            selectionRect: rect,
            screen: screen
        ) ?? cropped

        return CaptureResult(
            image: image,
            mode: .area,
            captureRect: captureRect,
            displayID: screen.displayID
        )
    }

    private func frozenWindowResult(
        window: WindowInfo,
        screen: NSScreen,
        frozenImage: CGImage
    ) -> CaptureResult? {
        let displayBounds = CGDisplayBounds(screen.displayID)
        let displayLocalRect = CaptureDisplayGeometry.displayLocalRect(
            fromGlobalTopLeftRect: window.frame,
            displayBounds: displayBounds
        )
        guard !displayLocalRect.isNull, !displayLocalRect.isEmpty else {
            return nil
        }

        let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
            fromTopLeftCaptureRect: displayLocalRect,
            screenHeight: displayBounds.height
        )
        let captureRect = Self.frozenWindowCaptureRect(
            windowRect: screenLocalRect,
            screenSize: displayBounds.size,
            windowLayer: window.windowLayer,
            appName: window.appName,
            appBundleIdentifier: window.appBundleIdentifier,
            captureWindowShadow: settings.captureWindowShadow
        )
        guard let frozenResult = frozenAreaResult(
            rect: captureRect,
            screen: screen,
            frozenImage: frozenImage
        ) else {
            return nil
        }

        return CaptureResult(
            image: frozenResult.image,
            mode: .window,
            captureRect: window.frame,
            windowName: window.title,
            appName: window.appName.isEmpty ? nil : window.appName,
            appBundleIdentifier: window.appBundleIdentifier,
            displayID: screen.displayID
        )
    }

    private func cursorCompositedIfNeeded(
        on image: CGImage,
        selectionRect: CGRect,
        screen: NSScreen
    ) -> CGImage? {
        guard settings.screenshotShowsCursor else { return image }

        let mouseLocation = NSEvent.mouseLocation
        guard screen.frame.contains(mouseLocation) else { return image }

        let screenLocalMouse = CGPoint(
            x: mouseLocation.x - screen.frame.minX,
            y: mouseLocation.y - screen.frame.minY
        )
        guard selectionRect.contains(screenLocalMouse) else { return image }

        return Self.compositeCursor(
            on: image,
            cursorLocation: screenLocalMouse,
            selectionRect: selectionRect
        )
    }

    private static func compositeCursor(
        on image: CGImage,
        cursorLocation: CGPoint,
        selectionRect: CGRect
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, selectionRect.width > 0, selectionRect.height > 0 else {
            return nil
        }

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let canvasRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(image, in: canvasRect)

        let cursor = NSCursor.arrow
        var cursorImageRect = NSRect(origin: .zero, size: cursor.image.size)
        guard let cursorImage = cursor.image.cgImage(
            forProposedRect: &cursorImageRect,
            context: nil,
            hints: nil
        ) else {
            return context.makeImage()
        }

        let scaleX = CGFloat(width) / selectionRect.width
        let scaleY = CGFloat(height) / selectionRect.height
        let cursorSize = cursor.image.size
        let cursorWidth = cursorSize.width * scaleX
        let cursorHeight = cursorSize.height * scaleY
        let pointX = (cursorLocation.x - selectionRect.minX) * scaleX
        let pointY = (cursorLocation.y - selectionRect.minY) * scaleY
        let hotSpot = cursor.hotSpot
        let drawRect = CGRect(
            x: pointX - hotSpot.x * scaleX,
            y: pointY - (cursorSize.height - hotSpot.y) * scaleY,
            width: cursorWidth,
            height: cursorHeight
        )

        context.draw(cursorImage, in: drawRect)
        return context.makeImage()
    }

    func handleCaptureResult(_ capturedResult: CaptureResult) {
        // Another app triggered this capture with no on-screen step. Tell the user visibly
        // (the notification alone is dropped without notification permission) and keep the
        // image off the clipboard and out of the cloud: the calling app could otherwise read
        // the screen through Knippi without its own screen-recording permission (audit P2b).
        let automated = automatedCaptureDeadline.map { Date() < $0 } ?? false
        if automated {
            Self.postNotification(
                title: String(localized: "Screenshot taken by another app"),
                body: String(localized: "Another app used Knippi to capture your screen.")
            )
            showToast(
                String(localized: "Screenshot taken by another app"),
                icon: "exclamationmark.triangle",
                iconColor: .systemYellow
            )
        }
        automatedCaptureDeadline = nil

        let result = captureResultWithPendingSource(capturedResult)
        // A plain capture follows the "after capture" mode; "Open editor" behaves like an explicit annotate.
        let action: PostCaptureAction = pendingAction == .default && settings.afterCaptureMode == .editor
            ? .annotate
            : pendingAction
        pendingAction = .default
        let outputResult = beautifiedResultIfNeeded(timestampedResultIfNeeded(result), action: action)

        if settings.playShutterSound, action.playsShutterSound {
            Self.shutterSound?.stop()
            Self.shutterSound?.play()
        }

        // Stable capture ID, used e.g. for the temporary clipboard file.
        let entryID = UUID()

        switch action {
        case .clipboard:
            copyScreenshotToClipboard(outputResult, entryID: entryID)
        case .annotate:
            // Open the editor on the same screen the capture came from.
            openAnnotationEditor(outputResult, anchorScreen: screenFor(result: result))
        case .inlineAnnotate:
            openInlineAnnotationEditor(outputResult, anchorScreen: screenFor(result: result))
        case .ocr:
            ocrCoordinator?.startVisualOCR(image: result.image, anchorScreen: screenFor(result: result))
        case .pin:
            pinToScreen(outputResult, anchor: anchorRect(for: result))
        case .save:
            saveCaptureAndReportFailure(outputResult)
        case .share:
            // Skip Quick Access, then upload in background.
            logDiagnostic("Cloud Share capture completed mode=\(outputResult.mode) displayID=\(outputResult.displayID)")
            if let coord = availableShareCoordinator() {
                Task { await self.performShareAfterCapture(result: outputResult, coord: coord) }
            } else if settings.isCloudShareConfigured {
                logDiagnostic("Cloud Share capture completed but credentials are unreadable")
                showCloudCredentialsUnreadable()
            } else {
                logDiagnostic("Cloud Share capture completed but coordinator is nil")
                showCloudShareNotSetUp()
            }
        case .default where settings.afterCaptureMode == .silent:
            let shouldAutoUpload = !automated && settings.cloudShareAutoUploadEnabled && shareCoordinator != nil
            let saveResult = applySilentPostCaptureActions(outputResult, entryID: entryID, automated: automated)
            if case .success(let savedURL) = saveResult, !automated {
                showSavedToast(savedURL)
            }
            if shouldAutoUpload, let coord = shareCoordinator {
                Task {
                    await self.performShareAfterCapture(result: outputResult, coord: coord)
                }
            }
        case .default:
            let shouldAutoUpload = !automated && settings.cloudShareAutoUploadEnabled && shareCoordinator != nil
            let savedFileURL = applyDefaultPostCaptureActions(outputResult, entryID: entryID, automated: automated)
            if settings.screenshotShowPreview {
                showQuickAccess(
                    for: outputResult,
                    entryID: entryID,
                    autoUpload: shouldAutoUpload,
                    preferredFileURL: savedFileURL,
                    autoSavedFile: savedFileURL.flatMap { SavedScreenshotFile(url: $0) },
                    animationSourceFrame: quickAccessAnimationSourceFrame(for: outputResult)
                )
            } else if shouldAutoUpload, let coord = shareCoordinator {
                Task {
                    await self.performShareAfterCapture(
                        result: outputResult,
                        coord: coord
                    )
                }
            }
        }
    }

    /// Knippi's own shutter sound „Tock“: a short (0.12 s), quiet, dark wooden knock,
    /// generated for Knippi (no third-party sound, no licence question). Replaced the
    /// macOS screen-capture sound on 2026-11-26 (Michael: „abgedroschen“). Falls back
    /// to the system sound if the bundled file is missing.
    private static let shutterSound: NSSound? = {
        if let url = Bundle.main.url(forResource: "Ausloeser-Tock", withExtension: "caf"),
           let sound = NSSound(contentsOf: url, byReference: true) {
            return sound
        }
        Logger(subsystem: "dev.mwlr.knippi", category: "capture")
            .error("Ausloeser-Tock.caf fehlt im Bundle – Systemton als Ersatz")
        let shutterPath = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
        if FileManager.default.fileExists(atPath: shutterPath),
           let sound = NSSound(contentsOf: URL(fileURLWithPath: shutterPath), byReference: true) {
            return sound
        }
        return NSSound(named: "Pop")
    }()

    /// `preferredFileURL`: the file auto-saved for this capture. `autoSavedFile`: that file
    /// with its identity right after the write — editing from the preview replaces exactly
    /// that file on save, never another file that later took its path.
    @discardableResult
    func showQuickAccess(
        for result: CaptureResult,
        entryID: UUID,
        autoUpload: Bool,
        preferredFileURL: URL? = nil,
        autoSavedFile: SavedScreenshotFile? = nil,
        pasteboard: NSPasteboard = .general,
        animationSourceFrame: NSRect? = nil
    ) -> QuickAccessWindow {
        // If the stack is full, evict the oldest (the one anchored at the
        // bottom slot) with a slide-off-left animation. The remaining
        // previews will slide down one slot as part of the restack below.
        while quickAccessWindows.count >= maxQuickAccessStackSize {
            let oldest = quickAccessWindows.removeFirst()
            oldest.onDismissedUnused?()
            oldest.slideOffLeftAndClose()
        }

        let captureScreen = NSScreen.screens.first { $0.displayID == result.displayID }
        let window = QuickAccessWindow(
            result: result,
            settings: settings,
            screen: captureScreen,
            shareCoordinator: shareCoordinator,
            autoUpload: autoUpload
        )

        // All callbacks capture the specific `window` weakly so the right
        // stack slot gets dismissed — not whichever one happens to be newest.
        window.onCopy = { [weak self, weak window] in
            guard let self, let window else { return }
            self.copyScreenshotToClipboard(
                result,
                entryID: entryID,
                preferredFileURL: preferredFileURL,
                pasteboard: pasteboard
            )
            self.dismissQuickAccessWindow(window)
        }
        window.onSave = { [weak self, weak window] in
            guard let self, let window else { return }
            let savedFileURL: URL
            switch self.writeScreenshot(
                result.image,
                sourceAppName: result.appName,
                sourceWindowTitle: result.windowName,
                date: result.timestamp
            ) {
            case .success(let url):
                savedFileURL = url
            case .failure(let error):
                let alreadyCopied = self.settings.screenshotAutoCopy
                    && self.settings.screenshotClipboardContent == .image
                if ScreenshotSaver.failureNeedsClipboardCopy(alreadyCopied: alreadyCopied) {
                    self.copyScreenshotToClipboard(result, entryID: entryID, pasteboard: pasteboard)
                }
                self.showSaveFailureToast(error, screen: window.targetScreen)
                return
            }
            if self.settings.screenshotAutoCopy,
               self.settings.screenshotClipboardContent == .filePath {
                self.copyScreenshotToClipboard(
                    result,
                    entryID: entryID,
                    preferredFileURL: savedFileURL,
                    pasteboard: pasteboard
                )
            }
            self.showSavedToast(savedFileURL, screen: window.targetScreen)
            self.dismissQuickAccessWindow(window)
        }
        window.onSaveAs = { [weak self, weak window] in
            guard let self, let window,
                  let savedFileURL = ScreenshotSavePanel.save(
                      result.image,
                      output: self.settings.screenshotOutputOptions,
                      date: result.timestamp,
                      sourceAppName: result.appName,
                      sourceWindowTitle: result.windowName,
                      template: self.settings.screenshotFilenameTemplate
                  ) else { return }
            if self.settings.screenshotAutoCopy,
               self.settings.screenshotClipboardContent == .filePath {
                self.copyScreenshotToClipboard(
                    result,
                    entryID: entryID,
                    preferredFileURL: savedFileURL,
                    pasteboard: pasteboard
                )
            }
            self.dismissQuickAccessWindow(window)
        }
        window.onAnnotate = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.openAnnotationEditor(result, anchorScreen: anchor, autoSavedFile: autoSavedFile)
        }
        window.onFindSensitive = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.openAnnotationEditor(
                result,
                anchorScreen: anchor,
                autoSavedFile: autoSavedFile,
                findsSensitiveDataOnOpen: true
            )
        }
        window.onPreview = { [weak self, weak window] in
            guard let self, let window else { return }
            self.openQuickAccessPreview(result, anchorScreen: window.targetScreen)
        }
        window.onPin = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.frame
            self.dismissQuickAccessWindow(window)
            self.pinToScreen(result, anchor: anchor)
        }
        window.onOCR = { [weak self, weak window] in
            guard let self, let window else { return }
            let anchor = window.targetScreen
            self.dismissQuickAccessWindow(window)
            self.ocrCoordinator?.startVisualOCR(image: result.image, anchorScreen: anchor)
        }
        window.onDismissedUnused = { [weak self] in
            self?.reopenLastClosedQuickAccess = { [weak self] in
                self?.showQuickAccess(for: result, entryID: entryID, autoUpload: false, preferredFileURL: preferredFileURL, autoSavedFile: autoSavedFile, pasteboard: pasteboard)
            }
        }
        window.onClose = { [weak self, weak window] in
            guard let self, let window else { return }
            window.onDismissedUnused?()
            self.dismissQuickAccessWindow(window)
        }

        quickAccessWindows.append(window)
        restackQuickAccessWindows(excluding: window)
        window.show(from: animationSourceFrame)
        return window
    }

    var hasQuickAccess: Bool { !quickAccessWindows.isEmpty }
    var canReopenQuickAccess: Bool { reopenLastClosedQuickAccess != nil }

    func saveAllQuickAccess() {
        quickAccessWindows.forEach { $0.onSave?() }
    }

    func closeAllQuickAccess() {
        let windows = quickAccessWindows
        quickAccessWindows = []
        windows.forEach { $0.close() }
    }

    func reopenQuickAccess() {
        let reopen = reopenLastClosedQuickAccess
        reopenLastClosedQuickAccess = nil
        reopen?()
    }

    private func openQuickAccessPreview(_ result: CaptureResult, anchorScreen: NSScreen?) {
        quickAccessPreviewWindow?.close()
        let previewWindow = QuickAccessPreviewWindow(image: result.image, anchorScreen: anchorScreen)
        previewWindow.onClose = { [weak self, weak previewWindow] in
            guard let self, self.quickAccessPreviewWindow === previewWindow else { return }
            self.quickAccessPreviewWindow = nil
        }
        quickAccessPreviewWindow = previewWindow
        previewWindow.show()
    }

    /// Remove a specific preview from the stack and close it, then slide the
    /// remaining previews on the same screen down to collapse the gap.
    private func dismissQuickAccessWindow(_ window: QuickAccessWindow) {
        guard let idx = quickAccessWindows.firstIndex(where: { $0 === window }) else {
            return
        }
        quickAccessWindows.remove(at: idx)
        window.close()
        restackQuickAccessWindows()
    }

    /// Reposition all preview windows using per-screen stacking: windows on
    /// the same screen share a stack (index 0 at the bottom, 1 above it, …),
    /// independent of windows on other screens.
    ///
    /// - Parameter skipAnimation: A window to position without animation
    ///   (used for the newly-created preview so it appears at the correct
    ///   slot immediately before its show() fade-in).
    private func restackQuickAccessWindows(excluding skipAnimation: QuickAccessWindow? = nil) {
        // Group windows by their target screen's displayID, preserving order
        // (oldest → newest within each group) so the oldest sits at index 0.
        var perScreen: [CGDirectDisplayID: [QuickAccessWindow]] = [:]
        for win in quickAccessWindows {
            let id = win.targetScreen.displayID
            perScreen[id, default: []].append(win)
        }
        for (_, windows) in perScreen {
            for (i, win) in windows.enumerated() {
                let animated = (win !== skipAnimation)
                win.repositionForStack(index: i, count: windows.count, animated: animated)
            }
        }
    }

    private func openAnnotationEditor(
        _ result: CaptureResult,
        anchorScreen: NSScreen? = nil,
        openedFileURL: URL? = nil,
        autoSavedFile: SavedScreenshotFile? = nil,
        findsSensitiveDataOnOpen: Bool = false
    ) {
        let screen = anchorScreen ?? screenFor(result: result)
        // The auto-saved file of this capture: an editor save replaces it, so the
        // unedited (e.g. unredacted) original doesn't stay next to the edit.
        var replaceableFile = autoSavedFile

        inlineAnnotationWindow?.close()
        inlineAnnotationWindow = nil
        // An earlier editor may still be open. Its callbacks must only clear
        // `annotationWindow` while it is still the current one, otherwise
        // closing it drops the reference to the newer editor (audit C18, 21.11.).
        weak var editor: AnnotationEditorWindow?
        let releaseEditor = { [weak self] in
            guard let self, self.annotationWindow === editor else { return }
            self.annotationWindow = nil
        }
        let newEditor = AnnotationEditorWindow(
            image: result.image,
            anchorScreen: screen,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            captureDate: result.timestamp,
            screenshotOutput: settings.screenshotOutputOptions,
            screenshotFilenameTemplate: settings.screenshotFilenameTemplate,
            findsSensitiveDataOnOpen: findsSensitiveDataOnOpen,
            onSave: { [weak self] (rendered: CGImage) -> Bool in
                guard let self else { return false }
                if let openedFileURL {
                    let didSave = self.handleOpenedFileSave(
                        rendered,
                        originalURL: openedFileURL,
                        sourceAppName: result.appName,
                        sourceWindowTitle: result.windowName,
                        date: result.timestamp
                    )
                    if didSave {
                        releaseEditor()
                    }
                    return didSave
                } else {
                    let savedURL = self.saveRenderedImage(
                        rendered,
                        sourceAppName: result.appName,
                        sourceWindowTitle: result.windowName,
                        date: result.timestamp,
                        replacing: replaceableFile
                    )
                    // Repeated saves keep replacing the same file instead of piling up copies.
                    // Re-read the identity: an atomic replace creates a new file.
                    // Save failed (the failure toast is already shown): keep the editor open
                    // so the annotations aren't lost.
                    guard let savedURL else { return false }
                    self.replaceCaptureOnClipboard(original: result.image, with: rendered, savedURL: savedURL)
                    if replaceableFile != nil {
                        replaceableFile = SavedScreenshotFile(url: savedURL)
                    }
                    releaseEditor()
                    return true
                }
            },
            onCopy: { [weak self] (rendered: CGImage) in
                self?.copyRenderedImage(rendered)
                replaceableFile = self?.replaceAutoSavedOriginal(with: rendered, original: replaceableFile)
                releaseEditor()
            },
            onPin: { [weak self] (rendered: CGImage, anchor: CGRect?) in
                replaceableFile = self?.replaceAutoSavedOriginal(with: rendered, original: replaceableFile)
                self?.pinRenderedImage(
                    rendered,
                    anchor: anchor,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp
                )
                releaseEditor()
            },
            onSavedAs: { [weak self] (rendered: CGImage) in
                replaceableFile = self?.replaceAutoSavedOriginal(with: rendered, original: replaceableFile)
            },
            onClose: {
                releaseEditor()
            }
        )
        editor = newEditor
        annotationWindow = newEditor
        annotationWindow?.show()
    }

    private func openInlineAnnotationEditor(_ result: CaptureResult, anchorScreen: NSScreen? = nil) {
        let screen = anchorScreen ?? screenFor(result: result)
        guard result.mode == .area,
              let screen,
              openInlineAnnotationEditor(result, screen: screen) else {
            openAnnotationEditor(result, anchorScreen: screen)
            return
        }
    }

    private func openInlineAnnotationEditor(_ result: CaptureResult, screen: NSScreen) -> Bool {
        let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
            fromTopLeftCaptureRect: result.captureRect,
            screenHeight: screen.frame.height
        )
        guard screenLocalRect.width > 0,
              screenLocalRect.height > 0,
              CaptureDisplayGeometry.displayScale(
                imageSize: CGSize(width: result.image.width, height: result.image.height),
                screenRect: screenLocalRect
              ) != nil else {
            return false
        }

        annotationWindow?.close()
        annotationWindow = nil
        inlineAnnotationWindow?.close()
        inlineAnnotationWindow = InlineAnnotationEditorWindow(
            image: result.image,
            screen: screen,
            screenLocalRect: screenLocalRect,
            onSave: { [weak self] rendered in
                self?.saveRenderedImage(
                    rendered,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp
                )
                self?.inlineAnnotationWindow = nil
            },
            onCopy: { [weak self] rendered in
                self?.copyRenderedImage(rendered)
                self?.inlineAnnotationWindow = nil
            },
            onPin: { [weak self] rendered, anchor in
                self?.pinRenderedImage(
                    rendered,
                    anchor: anchor,
                    sourceAppName: result.appName,
                    sourceWindowTitle: result.windowName,
                    date: result.timestamp
                )
                self?.inlineAnnotationWindow = nil
            },
            onClose: { [weak self] in
                self?.inlineAnnotationWindow = nil
            }
        )
        inlineAnnotationWindow?.show()
        return true
    }

    /// Look up the NSScreen whose displayID matches the capture. Returns nil
    /// if the originating display is no longer connected (rare — user
    /// unplugged the monitor between capture and action).
    private func screenFor(result: CaptureResult) -> NSScreen? {
        NSScreen.screens.first { $0.displayID == result.displayID }
    }

    private func anchorRect(for result: CaptureResult) -> CGRect {
        guard let screen = screenFor(result: result) else {
            return result.captureRect
        }
        let screenLocalRect = CaptureDisplayGeometry.screenLocalRect(
            fromTopLeftCaptureRect: result.captureRect,
            screenHeight: screen.frame.height
        )
        return globalRect(fromScreenLocalRect: screenLocalRect, screen: screen)
    }

    private func globalRect(fromScreenLocalRect rect: CGRect, screen: NSScreen) -> CGRect {
        CGRect(
            x: rect.origin.x + screen.frame.origin.x,
            y: rect.origin.y + screen.frame.origin.y,
            width: rect.width,
            height: rect.height
        )
    }

    private func pinToScreen(_ result: CaptureResult, anchor: CGRect) {
        pinRenderedImage(
            result.image,
            anchor: anchor,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            date: result.timestamp
        )
    }

    private func pinRenderedImage(
        _ image: CGImage,
        anchor: CGRect?,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date(),
        activatesApp: Bool = true
    ) {
        let controller = PinnedScreenshotController(
            image: image,
            anchorRect: anchor,
            activatesApp: activatesApp,
            onCopy: { [weak self] in
                self?.copyRenderedScreenshotToClipboard(image)
            },
            onSave: { [weak self] in
                self?.saveRenderedImage(
                    image,
                    sourceAppName: sourceAppName,
                    sourceWindowTitle: sourceWindowTitle,
                    date: date
                )
            },
            onDidClose: { [weak self] controllerID in
                self?.pinnedControllers.removeAll { $0.id == controllerID }
            }
        )
        pinnedControllers.append(controller)
        controller.show()
    }

    var hasPins: Bool { !pinnedControllers.isEmpty }
    var arePinsHidden: Bool { !pinnedControllers.isEmpty && pinnedControllers.allSatisfy(\.isHidden) }

    /// Hides every pin if any is showing, otherwise shows them all again.
    func togglePinsVisibility() {
        let hide = !arePinsHidden
        pinnedControllers.forEach { $0.setHidden(hide) }
    }

    private func copyRenderedScreenshotToClipboard(_ image: CGImage) {
        let temporaryFileStore = QuickAccessDragFileStore()
        ScreenshotClipboard.copy(
            image,
            content: settings.screenshotClipboardContent,
            imageFormat: settings.screenshotClipboardFormat
        ) {
            try temporaryFileStore.fileURL(
                for: image,
                id: UUID(),
                output: self.settings.screenshotOutputOptions,
                template: self.settings.screenshotFilenameTemplate
            )
        }
    }

    @discardableResult
    func copyScreenshotToClipboard(
        _ result: CaptureResult,
        entryID: UUID,
        preferredFileURL: URL? = nil,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        let temporaryFileStore = QuickAccessDragFileStore()
        let copied = ScreenshotClipboard.copy(
            result.image,
            content: settings.screenshotClipboardContent,
            imageFormat: settings.screenshotClipboardFormat,
            pasteboard: pasteboard
        ) {
            if let preferredFileURL,
               FileManager.default.isReadableFile(atPath: preferredFileURL.path) {
                return preferredFileURL
            }
            return try temporaryFileStore.fileURL(
                for: result.image,
                id: entryID,
                output: self.settings.screenshotOutputOptions,
                date: result.timestamp,
                sourceAppName: result.appName,
                sourceWindowTitle: result.windowName,
                template: self.settings.screenshotFilenameTemplate
            )
        }
        if copied {
            lastCaptureClipboardCopy = (result.image, pasteboard, pasteboard.changeCount)
        }
        return copied
    }

    /// After an editor save: if the clipboard still holds this capture (nothing copied since),
    /// put the edited image there, so an unredacted copy doesn't stay on the clipboard.
    private func replaceCaptureOnClipboard(original: CGImage, with rendered: CGImage, savedURL: URL) {
        guard let last = lastCaptureClipboardCopy,
              last.image === original,
              last.pasteboard.changeCount == last.changeCount else { return }
        let copied = ScreenshotClipboard.copy(
            rendered,
            content: settings.screenshotClipboardContent,
            imageFormat: settings.screenshotClipboardFormat,
            pasteboard: last.pasteboard
        ) {
            if FileManager.default.isReadableFile(atPath: savedURL.path) { return savedURL }
            return try QuickAccessDragFileStore().fileURL(
                for: rendered,
                id: UUID(),
                output: self.settings.screenshotOutputOptions,
                template: self.settings.screenshotFilenameTemplate
            )
        }
        // Repeated saves keep the clipboard on the newest edit.
        lastCaptureClipboardCopy = copied ? (original, last.pasteboard, last.pasteboard.changeCount) : nil
    }

    @discardableResult
    func applyDefaultPostCaptureActions(
        _ result: CaptureResult,
        entryID: UUID,
        automated: Bool = false,
        pasteboard: NSPasteboard = .general
    ) -> URL? {
        // Automated captures (another app via knippi://) never go to the clipboard and are
        // always saved, so the image is neither readable by that app nor lost (audit P2b).
        let autoCopy = settings.screenshotAutoCopy && !automated
        if autoCopy,
           settings.screenshotClipboardContent == .image {
            copyScreenshotToClipboard(
                result,
                entryID: entryID,
                pasteboard: pasteboard
            )
        }
        let savedFileURL = settings.screenshotAutoSave || automated
            ? saveCaptureAndReportFailure(
                result,
                alreadyCopied: autoCopy && settings.screenshotClipboardContent == .image,
                entryID: entryID,
                pasteboard: pasteboard
            )
            : nil
        if autoCopy,
           settings.screenshotClipboardContent == .filePath {
            copyScreenshotToClipboard(
                result,
                entryID: entryID,
                preferredFileURL: savedFileURL,
                pasteboard: pasteboard
            )
        }
        return savedFileURL
    }

    /// Saves a captured result; on failure the image is put on the clipboard (unless it already is)
    /// and a toast names the folder. Returns the saved URL, or nil on failure.
    @discardableResult
    private func saveCaptureAndReportFailure(
        _ result: CaptureResult,
        alreadyCopied: Bool = false,
        entryID: UUID = UUID(),
        pasteboard: NSPasteboard = .general
    ) -> URL? {
        switch writeScreenshot(
            result.image,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            date: result.timestamp
        ) {
        case .success(let url):
            return url
        case .failure(let error):
            if ScreenshotSaver.failureNeedsClipboardCopy(alreadyCopied: alreadyCopied) {
                copyScreenshotToClipboard(result, entryID: entryID, pasteboard: pasteboard)
            }
            showSaveFailureToast(error)
            return nil
        }
    }

    /// "Silent" after-capture mode: always copy to the clipboard and save to the output folder,
    /// independent of the Copy / Auto Save toggles. A failed save shows the failure toast
    /// (the image is on the clipboard in every case).
    @discardableResult
    func applySilentPostCaptureActions(
        _ result: CaptureResult,
        entryID: UUID,
        automated: Bool = false,
        pasteboard: NSPasteboard = .general
    ) -> Result<URL, ScreenshotSaveError> {
        var copied = false
        if !automated, settings.screenshotClipboardContent == .image {
            copied = copyScreenshotToClipboard(result, entryID: entryID, pasteboard: pasteboard)
        }
        let saveResult = writeScreenshot(
            result.image,
            sourceAppName: result.appName,
            sourceWindowTitle: result.windowName,
            date: result.timestamp
        )
        if !automated, settings.screenshotClipboardContent == .filePath {
            copied = copyScreenshotToClipboard(
                result,
                entryID: entryID,
                preferredFileURL: try? saveResult.get(),
                pasteboard: pasteboard
            )
        }
        if case .failure(let error) = saveResult {
            if ScreenshotSaver.failureNeedsClipboardCopy(alreadyCopied: copied) {
                copyScreenshotToClipboard(result, entryID: entryID, pasteboard: pasteboard)
            }
            showSaveFailureToast(error)
        }
        return saveResult
    }

    private func showSaveFailureToast(_ error: ScreenshotSaveError, screen: NSScreen? = nil) {
        let message: String
        switch error {
        case .encodingFailed:
            message = String(localized: "Couldn't save: the image couldn't be encoded – it is on the clipboard")
        case .folderUnavailable, .writeFailed:
            let folder = settings.exportLocation.path
                .replacingOccurrences(of: NSHomeDirectory(), with: "~")
            message = String(localized: "Couldn't save: \(folder) isn't reachable – the image is on the clipboard")
        }
        showToast(
            message,
            icon: "exclamationmark.triangle.fill",
            iconColor: .systemOrange,
            screen: screen
        )
    }

    private func writeScreenshot(
        _ image: CGImage,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date()
    ) -> Result<URL, ScreenshotSaveError> {
        writeScreenshot(
            image,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            date: date,
            replacing: nil
        ).map(\.url)
    }

    /// `replacing`: the auto-saved file of the same capture, which an editor save
    /// overwrites instead of putting the edit next to it (see `ScreenshotSaver.target`).
    private func writeScreenshot(
        _ image: CGImage,
        sourceAppName: String?,
        sourceWindowTitle: String?,
        date: Date,
        replacing original: SavedScreenshotFile?
    ) -> Result<ScreenshotSaveOutcome, ScreenshotSaveError> {
        guard let encoded = screenshotData(from: image) else { return .failure(.encodingFailed) }
        let directory = settings.screenshotMonthlyFolders
            ? FileNaming.monthlyDirectory(in: settings.exportLocation)
            : settings.exportLocation
        let url = FileNaming.generateFileURL(
            in: directory,
            type: .screenshot,
            format: encoded.format.fileFormat,
            date: date,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            template: settings.screenshotFilenameTemplate
        )
        return ScreenshotSaver.write(encoded.data, to: url, replacing: original)
    }

    private func screenshotData(from image: CGImage) -> (data: Data, format: ScreenshotOutputFormat)? {
        let output = settings.screenshotOutputOptions
        guard let data = ImageEncoders.default.encode(
            image, format: output.format, quality: output.quality
        ) else { return nil }
        return (data, output.format)
    }

    /// Copy, pin and "Save As" from the editor also put the edit over the auto-saved original
    /// of the capture, so an unredacted original doesn't stay in the folder (audit A2,
    /// Michael 21.11.: "ersetzen"). Never creates a new file. Returns the file to track next.
    private func replaceAutoSavedOriginal(with rendered: CGImage, original: SavedScreenshotFile?) -> SavedScreenshotFile? {
        guard let original, let encoded = screenshotData(from: rendered) else { return original }
        switch ScreenshotSaver.replaceOriginal(
            encoded.data, original: original, fileExtension: encoded.format.fileFormat.rawValue
        ) {
        case nil:
            return nil
        case .success(let url):
            NotificationCenter.default.post(name: .screenshotFileReplaced, object: url)
            showToast(String(localized: "Original in the folder replaced"))
            return SavedScreenshotFile(url: url)
        case .failure(let failure):
            Self.captureLogger.error("Auto-saved original kept: \(failure.reason, privacy: .private)")
            showToast(
                String(localized: "The unedited original is still in the folder"),
                icon: "exclamationmark.triangle.fill",
                iconColor: .systemOrange
            )
            return original
        }
    }

    /// Returns the file written, or nil on failure (image copied, failure toast shown).
    @discardableResult
    private func saveRenderedImage(
        _ image: CGImage,
        sourceAppName: String? = nil,
        sourceWindowTitle: String? = nil,
        date: Date = Date(),
        replacing original: SavedScreenshotFile? = nil
    ) -> URL? {
        switch writeScreenshot(
            image,
            sourceAppName: sourceAppName,
            sourceWindowTitle: sourceWindowTitle,
            date: date,
            replacing: original
        ) {
        case .success(let outcome):
            if outcome.replacedOriginal {
                // The history index drops the text it read from the replaced (e.g. unredacted) file.
                NotificationCenter.default.post(name: .screenshotFileReplaced, object: outcome.url)
                if let original, original.url != outcome.url {
                    NotificationCenter.default.post(name: .screenshotFileReplaced, object: original.url)
                }
                showToast(String(localized: "Saved – original replaced"))
            } else if let replaceError = outcome.replaceError {
                // Not replaceable (read-only, locked, other format) or the replace failed:
                // the unedited original is still on disk next to the edit.
                Self.captureLogger.error("Auto-saved original kept: \(replaceError, privacy: .private)")
                logDiagnostic("Auto-saved original kept; edit saved as \(outcome.url.lastPathComponent)")
                showToast(
                    String(localized: "Original couldn't be replaced – saved as a new file"),
                    icon: "exclamationmark.triangle.fill",
                    iconColor: .systemOrange
                )
            }
            return outcome.url
        case .failure(let error):
            copyRenderedScreenshotToClipboard(image)
            showSaveFailureToast(error)
            return nil
        }
    }

    private func copyRenderedImage(_ image: CGImage) {
        copyRenderedScreenshotToClipboard(image)
    }

    /// "Saved to Pictures/Knippi": names the folder the file actually went to.
    /// The toast has no buttons, so there is no "Show in Finder" here.
    private func showSavedToast(_ url: URL, screen: NSScreen? = nil) {
        let folder = url.deletingLastPathComponent().standardizedFileURL.path
        let home = NSHomeDirectory()
        let shown = folder.hasPrefix(home + "/") ? String(folder.dropFirst(home.count + 1)) : folder
        showToast(String(localized: "Saved to \(shown)"), screen: screen)
    }

    private func showToast(
        _ message: String,
        icon: String = "checkmark.circle.fill",
        iconColor: NSColor = .systemGreen,
        screen: NSScreen? = nil
    ) {
        toastWindow?.close()
        toastWindow = ToastWindow(message: message, icon: icon, iconColor: iconColor, screen: screen)
        toastWindow?.show()
    }

    // MARK: - Cloud Share Upload

    private func performShareAfterCapture(
        result: CaptureResult,
        coord: ShareCoordinator
    ) async {
        let image = result.image
        let output = settings.screenshotOutputOptions

        // Encode + write off the main actor so large images don't block the UI.
        logDiagnostic("Cloud Share encode starting size=\(image.width)x\(image.height)")
        let tempURL: URL? = await Task.detached(priority: .userInitiated) { () -> URL? in
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(output.format.fileFormat.rawValue)
            guard let data = ImageEncoders.default.encode(
                image, format: output.format, quality: output.quality
            ) else { return nil }
            do {
                try data.write(to: url)
                return url
            } catch {
                return nil
            }
        }.value

        guard let tempURL else {
            logDiagnostic("Cloud Share encode failed")
            Self.postNotification(
                title: String(localized: "Cloud share failed"),
                body: String(localized: "Couldn't encode capture for upload.")
            )
            return
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        do {
            logDiagnostic("Cloud Share upload starting")
            let url = try await coord.upload(file: tempURL, contentType: output.format.mimeType)
            // ShareCoordinator already copied the URL to clipboard on success.
            logDiagnostic("Cloud Share upload succeeded host=\(url.host ?? "unknown")")
            Self.postNotification(
                title: String(localized: "Cloud share ready"),
                body: String(localized: "Link copied to clipboard.")
            )
        } catch let err as ShareError {
            logDiagnostic("Cloud Share upload failed shareError=\(Self.humanizeShareError(err))")
            Self.postNotification(
                title: String(localized: "Cloud share failed"),
                body: Self.humanizeShareError(err)
            )
        } catch {
            logDiagnostic("Cloud Share upload failed error=\(error.localizedDescription)")
            Self.postNotification(
                title: String(localized: "Cloud share failed"),
                body: error.localizedDescription
            )
        }
    }

    private func logDiagnostic(_ message: String) {
        guard settings.diagnosticLoggingEnabled else { return }
        DiagnosticLogger.append(message, category: "Capture")
    }

    static func humanizeShareError(_ err: ShareError) -> String {
        switch err {
        case .invalidCredentials:
            return String(localized: "Cloud credentials are invalid.")
        case .network(let underlying):
            return String(localized: "Network error: \(underlying)")
        case .quotaExceeded:
            return String(localized: "Cloud quota exceeded.")
        case .publicAccessUnreachable:
            return String(localized: "Upload OK but public URL unreachable.")
        case .invalidURLPrefix(let reason):
            return String(localized: "Invalid URL prefix: \(reason)")
        case .notConfigured:
            return String(localized: "Cloud Share is not configured.")
        case .unknown(let detail):
            return detail
        }
    }

    /// Post a macOS user notification. Requests authorization on the first call.
    static func postNotification(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            center.add(request, withCompletionHandler: nil)
        }
    }

    // MARK: - Synchronous Display Capture

    /// Synchronously capture a display using CGDisplayCreateImage.
    /// Deprecated in macOS 14+ but still functional — loaded via dlsym
    /// to bypass the compile-time unavailability annotation.
    /// Required for freeze-screen: must capture before any window appears.
    // Create rule: the image comes back +1, and a function pointer carries no
    // ownership annotation, so it must be taken as retained or it leaks along
    // with its display-sized IOSurface.
    private typealias CGDisplayCreateImageFunc = @convention(c) (CGDirectDisplayID) -> Unmanaged<CGImage>?

    private static let cgDisplayCreateImage: CGDisplayCreateImageFunc? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let sym = dlsym(handle, "CGDisplayCreateImage") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGDisplayCreateImageFunc.self)
    }()

    /// Returns nil without Screen Recording permission: CGDisplayCreateImage
    /// would then hand back a wallpaper-only image instead of failing.
    /// Callers fall back to ScreenCaptureKit, which reports the real error.
    private static func syncCaptureDisplay(_ displayID: CGDirectDisplayID) -> CGImage? {
        let route = CaptureRoute.choose(
            preflight: CGPreflightScreenCaptureAccess(),
            syncAvailable: cgDisplayCreateImage != nil
        )
        guard route == .sync else { return nil }
        return cgDisplayCreateImage?(displayID)?.takeRetainedValue()
    }

    // MARK: - Capture Failures

    private static let captureLogger = Logger(subsystem: "dev.mwlr.knippi", category: "capture")

    /// Reports a failed capture visibly instead of only logging it.
    private func handleCaptureFailure(_ error: Error, context: String) {
        pendingAction = .default
        // A failed automated capture must not flag the user's next own capture
        // as "taken by another app".
        automatedCaptureDeadline = nil
        switch CaptureErrorPresentation.forError(error) {
        case .permissionMissing:
            Self.captureLogger.error("\(context, privacy: .public) failed: permission missing")
            CapturePermissionNotice.show()
        case let .generic(message):
            Self.captureLogger.error("\(context, privacy: .public) failed: \(message, privacy: .public)")
            showToast(
                String(localized: "Screenshot failed"),
                icon: "exclamationmark.triangle",
                iconColor: .systemYellow
            )
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return deviceDescription[key] as? CGDirectDisplayID ?? CGMainDisplayID()
    }
}
