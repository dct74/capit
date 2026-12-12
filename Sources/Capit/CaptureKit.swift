import Cocoa
import CoreGraphics
import ScreenCaptureKit

extension NSScreen {
    /// The CoreGraphics display id for this screen. Read from `deviceDescription` in three places
    /// before; it is one rule, so it lives in one place.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

enum CaptureError: Error, LocalizedError {
    case noScreenRecordingPermission
    case noShareableContent
    case noDisplay
    case imageCreationFailed
    case imageWriteFailed
    case cancelled

    var errorDescription: String? {
        switch self {
        case .noScreenRecordingPermission: return L10n.s("没有屏幕录制权限。请在 系统设置 → 隐私与安全性 → 屏幕录制 中授权 Capit。",
                           "Capit needs Screen Recording permission: System Settings → Privacy & Security → Screen Recording.")
        case .noShareableContent: return L10n.s("无法获取屏幕内容。", "Could not read the screen contents.")
        case .noDisplay: return L10n.s("找不到可截取的显示器。", "No display available to capture.")
        case .imageCreationFailed: return L10n.s("截图图像生成失败。", "Could not create the screenshot image.")
        case .imageWriteFailed: return L10n.s("无法编码或写入 PNG 图像。", "Could not encode or write the PNG.")
        case .cancelled: return L10n.s("已取消截图。", "Capture cancelled.")
        }
    }
}

/// Swift-friendly ScreenCaptureKit surface. Uses ScreenCaptureKit for stills on
/// macOS 14+, and falls back to the classic CGWindow / CGDisplay capture on older systems.
enum CaptureKit {

    static var isAuthorized: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func shareableContent() async throws -> SCShareableContent {
        guard isAuthorized else {
            throw CaptureError.noScreenRecordingPermission
        }
        do {
            return try await SCShareableContent.current
        } catch {
            throw CaptureError.noShareableContent
        }
    }

    static func capture(display: SCDisplay, includeCursor: Bool = false) async throws -> CGImage {
        if #available(macOS 14.0, *) {
            let scale = backingScale(for: display.displayID)
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int(CGFloat(display.width) * scale)
            config.height = Int(CGFloat(display.height) * scale)
            config.showsCursor = includeCursor
            if let img = try? await captureStill(filter: filter, config: config) {
                return img
            }
        }
        guard let img = CGDisplayCreateImage(display.displayID) else {
            throw CaptureError.imageCreationFailed
        }
        return img
    }

    @available(macOS 14.0, *)
    private static func captureStill(filter: SCContentFilter,
                                     config: SCStreamConfiguration) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureImage(contentFilter: filter,
                                             configuration: config) { image, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: CaptureError.imageCreationFailed)
                }
            }
        }
    }

    /// Points→pixels factor of the display being captured; 2.0 when it cannot be resolved.
    private static func backingScale(for displayID: CGDirectDisplayID) -> CGFloat {
        let screen = NSScreen.screens.first {
            $0.displayID == displayID
        }
        return screen?.backingScaleFactor ?? 2.0
    }
}
