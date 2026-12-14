// App/Sources/Capture/CaptureNotifications.swift
import Foundation

extension Notification.Name {
    /// Posted after the desktop (including any system alert) has been frozen.
    static let knippiCaptureDidFreezeDesktop = Notification.Name("knippiCaptureDidFreezeDesktop")
    /// Posted right after the screen pixels were sampled (every frozen capture and the
    /// synchronous full-screen shot). Knippi's own popover may close from here on.
    static let knippiCaptureDidSampleScreen = Notification.Name("knippiCaptureDidSampleScreen")
    /// Posted after the interactive capture overlay has been dismissed.
    static let knippiCaptureDidEnd = Notification.Name("knippiCaptureDidEnd")
}
