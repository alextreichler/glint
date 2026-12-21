import AppKit
import ScreenCaptureKit

struct Snapshot {
    let screen: NSScreen
    let image: CGImage
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Grabs every display in parallel. SCDisplay lookups are cached so a capture is a single
/// screenshot call per display, not a full shareable-content enumeration.
@MainActor
final class ScreenCapturer {
    private var displays: [CGDirectDisplayID: SCDisplay] = [:]

    func refresh() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        displays = Dictionary(content.displays.map { ($0.displayID, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func captureAll() async throws -> [Snapshot] {
        if displays.isEmpty { try await refresh() }
        do {
            return try await capture()
        } catch {
            // Display set may have changed under us; refresh once and retry.
            try await refresh()
            return try await capture()
        }
    }

    private func capture() async throws -> [Snapshot] {
        struct Job { let screen: NSScreen; let filter: SCContentFilter; let config: SCStreamConfiguration }
        var jobs: [Job] = []
        for screen in NSScreen.screens {
            guard let id = screen.displayID, let display = displays[id] else { continue }
            let scale = screen.backingScaleFactor
            let config = SCStreamConfiguration()
            config.width = Int(screen.frame.width * scale)
            config.height = Int(screen.frame.height * scale)
            config.showsCursor = false
            config.captureResolution = .best
            config.colorSpaceName = CGColorSpace.sRGB
            jobs.append(Job(screen: screen,
                            filter: SCContentFilter(display: display, excludingWindows: []),
                            config: config))
        }
        if jobs.isEmpty { throw CaptureError.noDisplays }

        let images = try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
            for (i, job) in jobs.enumerated() {
                let filter = job.filter, config = job.config
                group.addTask {
                    (i, try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config))
                }
            }
            var out = [CGImage?](repeating: nil, count: jobs.count)
            for try await (i, img) in group { out[i] = img }
            return out
        }
        return zip(jobs, images).compactMap { job, img in img.map { Snapshot(screen: job.screen, image: $0) } }
    }
}

enum CaptureError: LocalizedError {
    case noDisplays
    var errorDescription: String? { "No displays available to capture." }
}
