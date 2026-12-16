// App/Sources/OCR/OCRCoordinator.swift
import AppKit
import Observation
import os.log
import CaptureKit
import OCRKit
import SharedKit

private let logger = Logger(subsystem: "dev.mwlr.knippi", category: "OCR")

@MainActor
@Observable
final class OCRCoordinator {
    private let settings: AppSettings
    private var overlayWindows: [CaptureOverlayWindow] = []
    private var onboardingWindow: OCROnboardingWindow?
    private var ocrOverlayWindow: OCROverlayWindow?
    private var toastWindow: ToastWindow?

    init(settings: AppSettings) {
        self.settings = settings
    }

    // MARK: - Instant OCR

    func startInstantOCR() {
        if !settings.ocrOnboardingShown {
            showOnboarding { [weak self] in
                self?.beginInstantOCRFlow()
            }
        } else {
            beginInstantOCRFlow()
        }
    }

    private func beginInstantOCRFlow() {
        // Defer one run loop turn so the triggering event (menu click / global
        // hotkey) fully settles before the overlay becomes key — without the
        // previous fixed 150 ms wait on every invocation.
        DispatchQueue.main.async { [weak self] in
            self?.showOverlayForOCR()
        }
    }

    private func showOverlayForOCR() {
        dismissOverlay()
        for screen in NSScreen.screens {
            let overlay = CaptureOverlayWindow(
                screen: screen,
                settings: settings,
                handlesGlobalKeyEvents: overlayWindows.isEmpty,
                presetsDisabled: true
            )
            overlay.onAreaSelected = { [weak self] rect, screen in
                self?.dismissOverlay()
                self?.performInstantOCR(rect: rect, screen: screen)
            }
            overlay.onCancelled = { [weak self] in
                self?.dismissOverlay()
            }
            overlay.activate(mode: .area)
            overlayWindows.append(overlay)
        }
    }

    private func performInstantOCR(rect: CGRect, screen: NSScreen) {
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

                let result = try await ScreenCaptureManager.captureArea(
                    rect: screenRect,
                    displayID: displayID
                )


                // QR codes and barcodes win over the text around them (idea from Vorssaint 3.4.5):
                // copy the payload only, never open it.
                if await copyCodes(in: result.image, screen: screen) { return }

                let regions = try await OCRProcessFallback.recognize(
                    image: result.image,
                    detectURLs: false
                )
                let separator = settings.ocrKeepLineBreaks ? "\n" : " "
                let text = regions.map(\.text).joined(separator: separator)


                if text.isEmpty {
                    showToast(String(localized: "No text detected"), icon: "info.circle.fill", iconColor: .systemYellow, screen: screen)
                } else {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                    showToast(String(localized: "Copied \(text.count) characters"), screen: screen)
                }
            } catch {
                logger.error("Instant OCR failed: \(error.localizedDescription, privacy: .public)")
                if CaptureErrorPresentation.forError(error) == .permissionMissing {
                    CapturePermissionNotice.show()
                    return
                }
                showToast(String(localized: "OCR: \(error.localizedDescription)"), icon: "xmark.circle.fill", iconColor: .systemRed, screen: screen)
            }
        }
    }

    /// Copies the payloads of QR codes or barcodes in the image. Returns false when there are none,
    /// or when reading fails (logged; text recognition then runs as before).
    /// Vision runs off the main thread: its first call loads the model (1.7 s measured in tests).
    private func copyCodes(in image: CGImage, screen: NSScreen) async -> Bool {
        let codes: [String]
        do {
            codes = try await Task.detached(priority: .userInitiated) { try CodeReader.read(image: image) }.value
        } catch {
            logger.error("Code reading failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        guard !codes.isEmpty else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(codes.joined(separator: "\n"), forType: .string)
        logger.info("Copied \(codes.count, privacy: .public) code(s)")
        let message = codes.count == 1 ? String(localized: "QR code copied") : String(localized: "Copied \(codes.count) codes")
        if codes.contains(where: CodeReader.isLink) {
            showToast(message + " – " + String(localized: "check the link before opening it"), screen: screen)
        } else {
            showToast(message, screen: screen)
        }
        return true
    }

    // MARK: - Visual OCR

    /// - Parameter anchorScreen: The screen where the capture came from /
    ///   where the user was focused. When nil, the overlay falls back to the
    ///   primary display — use the nil form only when we genuinely don't know
    ///   (e.g. menu-bar invocation with no prior anchor).
    func startVisualOCR(image: CGImage, anchorScreen: NSScreen? = nil) {
        if !settings.ocrOnboardingShown {
            showOnboarding { [weak self] in
                self?.beginVisualOCR(image: image, anchorScreen: anchorScreen)
            }
        } else {
            beginVisualOCR(image: image, anchorScreen: anchorScreen)
        }
    }

    private func beginVisualOCR(image: CGImage, anchorScreen: NSScreen?) {
        Task {
            do {
                let regions = try await OCRProcessFallback.recognize(
                    image: image,
                    detectURLs: settings.ocrDetectLinks
                )

                if regions.isEmpty {
                    showToast(String(localized: "No text detected"), icon: "info.circle.fill", iconColor: .systemYellow)
                    return
                }

                showOCROverlay(image: image, regions: regions, anchorScreen: anchorScreen)
            } catch {
                logger.error("Visual OCR failed: \(error.localizedDescription, privacy: .public)")
                showToast(String(localized: "OCR: \(error.localizedDescription)"), icon: "xmark.circle.fill", iconColor: .systemRed)
            }
        }
    }

    private func showOCROverlay(image: CGImage, regions: [TextRegion], anchorScreen: NSScreen?) {
        ocrOverlayWindow?.close()
        // "Copy All" joins like Instant OCR does (audit Q13, 21.11.).
        ocrOverlayWindow = OCROverlayWindow(
            image: image,
            regions: regions,
            lineSeparator: settings.ocrKeepLineBreaks ? "\n" : " ",
            anchorScreen: anchorScreen
        )
        ocrOverlayWindow?.onClose = { [weak self] in
            self?.ocrOverlayWindow = nil
        }
        ocrOverlayWindow?.show()
    }

    // MARK: - Onboarding

    private func showOnboarding(then action: @escaping () -> Void) {
        // Tear down any existing panel first (same pattern as showOCROverlay):
        // re-triggering OCR while onboarding is still open would otherwise
        // orphan the old panel with its repeatForever animations running.
        onboardingWindow?.close()
        onboardingWindow = OCROnboardingWindow(onDismiss: { [weak self] in
            self?.settings.ocrOnboardingShown = true
            self?.onboardingWindow?.close()
            action()
        })
        onboardingWindow?.onClose = { [weak self] in
            self?.onboardingWindow = nil
        }
        onboardingWindow?.show()
    }

    // MARK: - Helpers

    private func dismissOverlay() {
        for window in overlayWindows {
            window.deactivate()
        }
        overlayWindows.removeAll()
    }

    private func showToast(_ message: String, icon: String = "checkmark.circle.fill", iconColor: NSColor = .systemGreen, screen: NSScreen? = nil) {
        toastWindow?.orderOut(nil)
        toastWindow = ToastWindow(message: message, icon: icon, iconColor: iconColor, screen: screen)
        toastWindow?.show()
    }
}
